//! Shared HTTP/1.1 client wrapper with per-URL config, proxy, cookies, auth and WebDAV support.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Config = @import("config.zig").Config;
const http_cfg = @import("http_config.zig");
const http_cookie = @import("http_cookie.zig");
const cred_mod = @import("net_credential.zig");
const t = @import("transport.zig");
const Str = []const u8;
const eq = t.eq;
const fmt = t.fmt;

pub const Header = struct {
    name: Str,
    value: Str,
};

pub const Response = struct {
    status: u16,
    content_type: ?Str = null,
    location: ?Str = null,
    www_authenticate: std.ArrayList(Str) = .empty,
    headers: std.ArrayList(Header) = .empty,
    body: []u8 = &.{},

    pub fn getHeader(self: *const Response, name: Str) ?Str {
        for (self.headers.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

pub const SslVersion = enum {
    default,
    tls_1_2,
    tls_1_3,
};

pub const HttpClient = struct {
    c: *Ctx,
    cfg: *const Config,
    client: std.http.Client,
    extra_headers: std.ArrayList(std.http.Header) = .empty,
    jar: http_cookie.Jar = .{},
    cookie_file: ?Str = null,
    save_cookies: bool = false,
    user_agent: ?Str = null,
    cred: cred_mod.Credential,
    authorization: ?Str = null,
    approved: bool = false,
    origin: std.Uri,
    follow_redirects: bool = true,
    follow_all: bool = false,
    ssl_verify: bool = true,
    ssl_version: SslVersion = .default,
    ssl_cert: ?Str = null,
    ssl_key: ?Str = null,
    proxy_url: ?Str = null,
    proxy: ?*std.http.Client.Proxy = null,
    ca_initialized: bool = false,

    pub fn init(c: *Ctx, cfg: *const Config, url: Str) !HttpClient {
        return initForOrigin(c, cfg, url, true);
    }

    fn initForOrigin(c: *Ctx, cfg: *const Config, url: Str, original: bool) !HttpClient {
        const a = c.gpa;
        const follow = http_cfg.get(cfg, url, "followRedirects") orelse "initial";
        const initial = std.ascii.eqlIgnoreCase(follow, "initial");
        const follow_all = !initial and http_cfg.getBool(cfg, url, "followRedirects", false);
        var self: HttpClient = .{
            .c = c,
            .cfg = cfg,
            .client = .{ .allocator = std.heap.smp_allocator, .io = c.io },
            .cred = try cred_mod.Credential.url(c, url, false),
            .origin = try std.Uri.parse(url),
            .follow_redirects = initial or follow_all,
            .follow_all = follow_all,
            .user_agent = c.env.get("GIT_HTTP_USER_AGENT") orelse http_cfg.get(cfg, url, "userAgent"),
        };
        errdefer self.client.deinit();

        if (self.user_agent) |ua| try validateField(ua);
        try self.configureTls(url);
        try self.configureProxy(url);
        if (!original) {
            self.ssl_cert = null;
            self.ssl_key = null;
            return self;
        }
        try http_cfg.collectExtraHeaders(a, cfg, url, &self.extra_headers);

        self.cookie_file = http_cfg.get(cfg, url, "cookieFile");
        self.save_cookies = http_cfg.getBool(cfg, url, "saveCookies", false);
        if (self.cookie_file) |cf| {
            if (cf.len > 0) {
                self.jar = try http_cookie.Jar.load(c, cf);
            }
        }
        return self;
    }

    pub fn deinit(self: *HttpClient) void {
        if (self.save_cookies) {
            if (self.cookie_file) |cf| {
                if (cf.len > 0) self.jar.save(self.c, cf) catch {};
            }
        }
        self.client.deinit();
    }

    fn configureTls(self: *HttpClient, url: Str) !void {
        const c = self.c;
        const cfg = self.cfg;
        // Git 2.43 checks presence, including an empty value or "0".
        self.ssl_verify = c.env.get("GIT_SSL_NO_VERIFY") == null and http_cfg.getBool(cfg, url, "sslVerify", true);

        if (c.env.get("GIT_SSL_VERSION") orelse http_cfg.get(cfg, url, "sslVersion")) |v| {
            if (v.len == 0 or std.ascii.eqlIgnoreCase(v, "default") or
                std.ascii.eqlIgnoreCase(v, "tlsv1") or
                std.ascii.eqlIgnoreCase(v, "tlsv1.0") or
                std.ascii.eqlIgnoreCase(v, "tlsv1.1") or
                std.ascii.eqlIgnoreCase(v, "tlsv1.2"))
            {
                // Matches git/libcurl: tlsv1.2 sets minimum TLS 1.2 (allows 1.2 and 1.3).
                self.ssl_version = .default;
            } else if (std.ascii.eqlIgnoreCase(v, "tlsv1.3")) {
                self.ssl_version = .tls_1_3;
            } else {
                return error.UnsupportedSslVersion;
            }
        }

        self.ssl_cert = c.env.get("GIT_SSL_CERT") orelse http_cfg.get(cfg, url, "sslCert");
        self.ssl_key = c.env.get("GIT_SSL_KEY") orelse http_cfg.get(cfg, url, "sslKey");

        if (!self.ssl_verify) return;
        const info = c.env.get("GIT_SSL_CAINFO") orelse http_cfg.get(cfg, url, "sslCAInfo");
        const path = c.env.get("GIT_SSL_CAPATH") orelse http_cfg.get(cfg, url, "sslCAPath");
        if (info == null and path == null) return;
        const now = std.Io.Clock.real.now(c.io);
        const gpa = self.client.allocator;
        if (info) |file| try self.client.ca_bundle.addCertsFromFilePath(gpa, c.io, now, std.Io.Dir.cwd(), file);
        if (path) |dir| try self.client.ca_bundle.addCertsFromDirPath(gpa, c.io, std.Io.Dir.cwd(), dir);
        self.client.now = now;
        self.ca_initialized = true;
    }

    fn configureProxy(self: *HttpClient, url: Str) !void {
        const raw = http_cfg.resolveProxy(self.c, self.cfg, url) orelse return;
        self.proxy_url = raw;
        const proxy = try http_cfg.parseClientProxy(self.c.gpa, raw);
        self.proxy = proxy;
        self.client.http_proxy = proxy;
        self.client.https_proxy = proxy;
    }

    pub fn ensureCaBundle(self: *HttpClient) !void {
        if (self.ca_initialized) return;
        const now = std.Io.Clock.real.now(self.c.io);
        try self.client.ca_bundle.rescan(self.client.allocator, self.c.io, now);
        self.client.now = now;
        self.ca_initialized = true;
    }

    fn parseStdMethod(method: Str) ?std.http.Method {
        if (eq(method, "GET")) return .GET;
        if (eq(method, "HEAD")) return .HEAD;
        if (eq(method, "POST")) return .POST;
        if (eq(method, "PUT")) return .PUT;
        if (eq(method, "DELETE")) return .DELETE;
        if (eq(method, "OPTIONS")) return .OPTIONS;
        if (eq(method, "PATCH")) return .PATCH;
        return null;
    }

    pub fn sameOrigin(self: *const HttpClient, uri: std.Uri) !bool {
        const origin = self.origin;
        if (!std.ascii.eqlIgnoreCase(origin.scheme, uri.scheme)) return false;
        const default = http_cfg.defaultPort(uri.scheme);
        if ((origin.port orelse default) != (uri.port orelse default)) return false;
        const a = self.c.gpa;
        return std.ascii.eqlIgnoreCase((try origin.getHostAlloc(a)).bytes, (try uri.getHostAlloc(a)).bytes);
    }

    pub fn send(
        self: *HttpClient,
        method: Str,
        url: Str,
        content_type: ?Str,
        req_headers: []const Header,
        payload: ?[]const u8,
        allow_auth: bool,
    ) !Response {
        var target = url;
        for (0..6) |_| {
            const res = try self.sendOnce(method, target, content_type, req_headers, payload, allow_auth);
            if (!self.follow_all or !isRedirect(res.status) or
                !(eq(method, "GET") or eq(method, "HEAD") or eq(method, "POST"))) return res;
            const next = try resolveUrl(self.c, target, res.location orelse return error.BadRedirect);
            if (!try self.sameOrigin(try std.Uri.parse(next))) {
                try self.c.err.print("warning: redirecting to {s}\n", .{next});
            }
            target = next;
        }
        return error.RedirectLoop;
    }

    // A redirected request or alternate must not reuse the original
    // credential, auth retry, extra headers, cookie file or client key.
    pub fn sendOnce(
        self: *HttpClient,
        method: Str,
        url: Str,
        content_type: ?Str,
        req_headers: []const Header,
        payload: ?[]const u8,
        allow_auth: bool,
    ) !Response {
        try validateField(url);
        if (content_type) |ct| try validateField(ct);
        for (req_headers) |h| {
            try validateField(h.name);
            try validateField(h.value);
        }
        const uri = try std.Uri.parse(url);
        if (http_cfg.defaultPort(uri.scheme) == 0) return error.BadRedirect;
        if (try self.sameOrigin(uri)) return self.request(method, url, content_type, req_headers, payload, allow_auth);

        var foreign = try initForOrigin(self.c, self.cfg, url, false);
        defer foreign.deinit();
        return foreign.request(method, url, content_type, req_headers, payload, false);
    }

    /// Execute a single HTTP request (handles 401 Basic auth retry automatically if `allow_auth`).
    fn request(
        self: *HttpClient,
        method: Str,
        url: Str,
        content_type: ?Str,
        req_headers: []const Header,
        payload: ?[]const u8,
        allow_auth: bool,
    ) !Response {
        const c = self.c;
        const a = c.gpa;
        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            var uri = try std.Uri.parse(url);
            uri.user = null;
            uri.password = null;
            const host_name = try uri.getHostAlloc(a);
            const host = host_name.bytes;
            try validateField(host);
            const path = componentRaw(uri.path);
            const now_sec = std.Io.Clock.real.now(c.io).toSeconds();

            var hdrs: std.ArrayList(std.http.Header) = .empty;
            try hdrs.appendSlice(a, self.extra_headers.items);
            for (req_headers) |h| try hdrs.append(a, .{ .name = h.name, .value = h.value });
            if (try self.jar.headerFor(a, uri.scheme, host, path, now_sec)) |cookie_hdr| {
                try hdrs.append(a, .{ .name = "Cookie", .value = cookie_hdr });
            }
            // std.http.Client permits an unauthenticated EOF on TLS.
            const use_custom = std.ascii.eqlIgnoreCase(uri.scheme, "https") or
                self.proxy != null or parseStdMethod(method) == null;
            if (use_custom) {
                if (self.user_agent) |ua| {
                    try hdrs.append(a, .{ .name = "User-Agent", .value = ua });
                }
            }

            const res = if (use_custom)
                try self.sendRaw(method, uri, host, hdrs.items, content_type, payload)
            else
                try self.sendStd(parseStdMethod(method).?, uri, hdrs.items, content_type, payload);

            // Ingest Set-Cookie headers
            for (res.headers.items) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "Set-Cookie")) {
                    self.jar.ingestSetCookie(a, host, path, h.value, now_sec) catch {};
                }
            }

            if (res.status == 401 and allow_auth) {
                if (self.authorization != null) {
                    try self.cred.action(c, self.cfg, "erase");
                    return error.AuthenticationFailed;
                }
                for (res.www_authenticate.items) |wa| {
                    try self.cred.auth.append(a, wa);
                }
                try self.cred.action(c, self.cfg, "get");
                const pair = fmt(c, "{s}:{s}", .{ self.cred.username.?, self.cred.password.? });
                self.authorization = fmt(c, "Basic {b64}", .{pair});
                continue;
            }
            if (res.status >= 200 and res.status < 300 and self.authorization != null and !self.approved) {
                try self.cred.action(c, self.cfg, "store");
                self.approved = true;
            }
            return res;
        }
        return error.AuthenticationFailed;
    }

    fn sendStd(
        self: *HttpClient,
        method: std.http.Method,
        uri: std.Uri,
        hdrs: []const std.http.Header,
        content_type: ?Str,
        payload: ?[]const u8,
    ) !Response {
        const a = self.c.gpa;
        var req = try self.client.request(method, uri, .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .extra_headers = hdrs,
            .headers = .{
                .authorization = if (self.authorization) |auth| .{ .override = auth } else .omit,
                .content_type = if (content_type) |ct| .{ .override = ct } else .omit,
                .user_agent = if (self.user_agent) |ua| .{ .override = ua } else .default,
                .accept_encoding = .{ .override = "identity" },
            },
        });
        defer req.deinit();
        if (payload) |data| {
            // std.http.Client.Request.sendBodyComplete takes []u8
            const mutable = try a.dupe(u8, data);
            try req.sendBodyComplete(mutable);
        } else {
            try req.sendBodiless();
        }
        var res = try req.receiveHead(&.{});
        var out: Response = .{
            .status = @intFromEnum(res.head.status),
            .content_type = if (res.head.content_type) |ct| try a.dupe(u8, ct) else null,
            .location = if (res.head.location) |loc| try a.dupe(u8, loc) else null,
        };
        var it = res.head.iterateHeaders();
        while (it.next()) |h| {
            const name = try a.dupe(u8, h.name);
            const value = try a.dupe(u8, h.value);
            try out.headers.append(a, .{ .name = name, .value = value });
            if (std.ascii.eqlIgnoreCase(name, "WWW-Authenticate")) {
                try out.www_authenticate.append(a, value);
            }
        }
        if (method != .HEAD and out.status != 204 and out.status != 304) {
            var transfer: [8192]u8 = undefined;
            const r = res.reader(&transfer);
            out.body = try r.allocRemaining(a, .limited(128 * 1024 * 1024));
        }
        return out;
    }

    fn sendRaw(
        self: *HttpClient,
        method: Str,
        uri: std.Uri,
        host: Str,
        hdrs: []const std.http.Header,
        content_type: ?Str,
        payload: ?[]const u8,
    ) !Response {
        const c = self.c;
        const is_https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
        const target_port: u16 = uri.port orelse if (is_https) @as(u16, 443) else 80;

        // Connect TCP (either directly or through proxy)
        var stream: std.Io.net.Stream = undefined;
        var use_proxy_absolute_uri = false;
        if (self.proxy) |proxy| {
            stream = try connectTcp(c, proxy.host.bytes, proxy.port);
            if (is_https) {
                errdefer stream.close(c.io);
                try doHttpConnectTunnel(c, &stream, host, target_port, proxy.authorization);
            } else {
                use_proxy_absolute_uri = true;
            }
        } else {
            stream = try connectTcp(c, host, target_port);
        }
        defer stream.close(c.io);

        if (is_https) {
            if (self.ssl_verify) try self.ensureCaBundle();
            const tls_mod = @import("http_tls.zig");
            return try tls_mod.exchangeHttps(self, &stream, method, uri, host, target_port, hdrs, content_type, payload);
        }

        var in_buf: [8192]u8 = undefined;
        var out_buf: [8192]u8 = undefined;
        var sr = stream.reader(c.io, &in_buf);
        var sw = stream.writer(c.io, &out_buf);
        return try exchangeHttp11(
            c,
            &sr.interface,
            &sw.interface,
            method,
            uri,
            host,
            target_port,
            use_proxy_absolute_uri,
            if (use_proxy_absolute_uri) self.proxy.?.authorization else null,
            self.authorization,
            hdrs,
            content_type,
            payload,
        );
    }
};

fn validateField(value: Str) !void {
    if (std.mem.indexOfAny(u8, value, "\r\n\x00") != null) return error.InvalidHeader;
}

pub fn isRedirect(status: u16) bool {
    return switch (status) {
        301, 302, 303, 307, 308 => true,
        else => false,
    };
}

pub fn resolveUrl(c: *Ctx, base: Str, location: Str) !Str {
    if (location.len == 0 or location.len > 8192) return error.BadRedirect;
    try validateField(location);
    var uri = try std.Uri.parse(base);
    uri.user = null;
    uri.password = null;
    var buffer = try c.gpa.alloc(u8, 2 * location.len + base.len + 1);
    @memcpy(buffer[0..location.len], location);
    const next = try uri.resolveInPlace(location.len, &buffer);
    if (next.user != null or next.host == null or http_cfg.defaultPort(next.scheme) == 0)
        return error.BadRedirect;
    return fmt(c, "{f}", .{next});
}

fn componentRaw(comp: std.Uri.Component) Str {
    return switch (comp) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
}

pub fn connectTcp(c: *Ctx, host: Str, port: u16) !std.Io.net.Stream {
    const opts: std.Io.net.IpAddress.ConnectOptions = .{ .mode = .stream };
    if (std.Io.net.IpAddress.parse(host, port)) |addr| {
        return try addr.connect(c.io, opts);
    } else |_| {
        const hn = try std.Io.net.HostName.init(host);
        return try hn.connect(c.io, port, opts);
    }
}

fn doHttpConnectTunnel(c: *Ctx, stream: *std.Io.net.Stream, host: Str, port: u16, proxy_auth: ?Str) !void {
    var in_buf: [4096]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var sr = stream.reader(c.io, &in_buf);
    var sw = stream.writer(c.io, &out_buf);
    const is_v6 = std.mem.indexOfScalar(u8, host, ':') != null;
    const host_fmt = if (is_v6) fmt(c, "[{s}]:{d}", .{ host, port }) else fmt(c, "{s}:{d}", .{ host, port });
    try sw.interface.print("CONNECT {s} HTTP/1.1\r\nHost: {s}\r\n", .{ host_fmt, host_fmt });
    if (proxy_auth) |auth| {
        try sw.interface.print("Proxy-Authorization: {s}\r\n", .{auth});
    }
    try sw.interface.writeAll("\r\n");
    try sw.interface.flush();

    const status_line = try sr.interface.takeDelimiterInclusive('\n');
    const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return error.ProxyConnectFailed;
    const rest = std.mem.trimStart(u8, status_line[sp1 + 1 ..], " ");
    const sp2 = std.mem.indexOfAny(u8, rest, " \r\n") orelse rest.len;
    const code = std.fmt.parseInt(u16, rest[0..sp2], 10) catch return error.ProxyConnectFailed;
    while (true) {
        const line = try sr.interface.takeDelimiterInclusive('\n');
        const trimmed = std.mem.trimEnd(u8, line, "\r\n");
        if (trimmed.len == 0) break;
    }
    if (code < 200 or code >= 300) return error.ProxyConnectFailed;
}

pub fn exchangeHttp11(
    c: *Ctx,
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    method: Str,
    uri: std.Uri,
    host: Str,
    port: u16,
    absolute_uri: bool,
    proxy_auth: ?Str,
    authorization: ?Str,
    hdrs: []const std.http.Header,
    content_type: ?Str,
    payload: ?[]const u8,
) !Response {
    const a = c.gpa;
    const is_https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    const default_port: u16 = if (is_https) 443 else 80;
    const is_v6 = std.mem.indexOfScalar(u8, host, ':') != null;
    const host_header = if (port == default_port)
        (if (is_v6) fmt(c, "[{s}]", .{host}) else host)
    else
        (if (is_v6) fmt(c, "[{s}]:{d}", .{ host, port }) else fmt(c, "{s}:{d}", .{ host, port }));

    const raw_path = componentRaw(uri.path);
    const path_part = if (raw_path.len == 0) "/" else raw_path;
    const query_part = if (uri.query) |q| fmt(c, "?{s}", .{componentRaw(q)}) else "";
    const target = if (absolute_uri)
        fmt(c, "{s}://{s}{s}{s}", .{ uri.scheme, host_header, path_part, query_part })
    else
        fmt(c, "{s}{s}", .{ path_part, query_part });

    try w.print("{s} {s} HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\nAccept-Encoding: identity\r\n", .{ method, target, host_header });
    if (proxy_auth) |pa| try w.print("Proxy-Authorization: {s}\r\n", .{pa});
    if (authorization) |auth| try w.print("Authorization: {s}\r\n", .{auth});
    if (content_type) |ct| try w.print("Content-Type: {s}\r\n", .{ct});
    for (hdrs) |h| try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    if (payload) |data| {
        try w.print("Content-Length: {d}\r\n\r\n", .{data.len});
        try w.writeAll(data);
    } else {
        try w.writeAll("\r\n");
    }
    try w.flush();

    const status_line = try r.takeDelimiterInclusive('\n');
    const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return error.HttpFailure;
    const rest = std.mem.trimStart(u8, status_line[sp1 + 1 ..], " ");
    const sp2 = std.mem.indexOfAny(u8, rest, " \r\n") orelse rest.len;
    const code = std.fmt.parseInt(u16, rest[0..sp2], 10) catch return error.HttpFailure;

    var out: Response = .{ .status = code };
    var content_length: ?usize = null;
    var chunked = false;
    while (true) {
        const raw_line = try r.takeDelimiterInclusive('\n');
        const line = std.mem.trimEnd(u8, raw_line, "\r\n");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = try a.dupe(u8, std.mem.trim(u8, line[0..colon], " \t"));
        const value = try a.dupe(u8, std.mem.trim(u8, line[colon + 1 ..], " \t"));
        try out.headers.append(a, .{ .name = name, .value = value });
        if (std.ascii.eqlIgnoreCase(name, "Content-Type")) out.content_type = value;
        if (std.ascii.eqlIgnoreCase(name, "Location")) out.location = value;
        if (std.ascii.eqlIgnoreCase(name, "WWW-Authenticate")) try out.www_authenticate.append(a, value);
        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
            content_length = std.fmt.parseInt(usize, value, 10) catch null;
        }
        if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding") and std.ascii.indexOfIgnoreCase(value, "chunked") != null) {
            chunked = true;
        }
    }

    if (eq(method, "HEAD") or code == 204 or code == 304) return out;
    const limit: usize = 128 * 1024 * 1024;
    if (chunked) {
        var buf: std.Io.Writer.Allocating = .init(a);
        while (true) {
            const sz_line = try r.takeDelimiterInclusive('\n');
            const sz_str = std.mem.sliceTo(std.mem.trimEnd(u8, sz_line, "\r\n"), ';');
            const n = try std.fmt.parseInt(usize, std.mem.trim(u8, sz_str, " \t"), 16);
            if (n > limit - buf.written().len) return error.StreamTooLong;
            if (n == 0) {
                // The last chunk is followed by trailers and a final empty line.
                while (true) {
                    const trailer = try r.takeDelimiterInclusive('\n');
                    if (eq(trailer, "\r\n")) break;
                    if (std.mem.indexOfScalar(u8, trailer, ':') == null) return error.HttpFailure;
                }
                break;
            }
            try r.streamExact(&buf.writer, n);
            if (!eq(try r.takeDelimiterInclusive('\n'), "\r\n")) return error.HttpFailure;
        }
        out.body = buf.written();
    } else if (content_length) |n| {
        if (n > limit) return error.StreamTooLong;
        const buf = try a.alloc(u8, n);
        try r.readSliceAll(buf);
        out.body = buf;
    } else {
        out.body = try r.allocRemaining(a, .limited(limit));
    }
    return out;
}

test "redirects strip userinfo and distinguish origins by effective port" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c: Ctx = undefined;
    c.gpa = arena.allocator();
    const base = "https://u:p@example.org/repo/info/refs";
    var client: HttpClient = undefined;
    client.c = &c;
    client.origin = try std.Uri.parse(base);
    try std.testing.expect(try client.sameOrigin(try std.Uri.parse("https://EXAMPLE.org:443/")));
    try std.testing.expect(!try client.sameOrigin(try std.Uri.parse("https://example.org:8443/")));
    try std.testing.expect(!try client.sameOrigin(try std.Uri.parse("http://example.org:443/")));
    try std.testing.expectEqualStrings("https://example.org/other", try resolveUrl(&c, base, "/other"));
    for ([_]Str{ "file:///repo", "https://u:p@other.org/", "/x\r\nX: injected" }) |url|
        try std.testing.expectError(if (url[0] == '/') error.InvalidHeader else error.BadRedirect, resolveUrl(&c, base, url));
}
