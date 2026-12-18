//! One smart HTTP discovery, followed by a separate POST per RPC.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Config = @import("config.zig").Config;
const t = @import("transport.zig");
const pkt = @import("pktline.zig");
const eq = t.eq;
const fmt = t.fmt;
const Str = []const u8;
const Headers = std.ArrayList(std.http.Header);
const Client = std.http.Client;

pub const Session = struct {
    c: *Ctx,
    client: Client,
    base: Str,
    service: Str,
    headers: Headers = .empty,
    response: std.Io.Reader = undefined,
    request: std.Io.Writer.Allocating,
    redirect: bool,
    cfg: *const Config,
    cred: @import("net_credential.zig").Credential,
    authorization: ?Str = null,
    approved: bool = false,

    pub fn open(c: *Ctx, cfg: *const Config, url: Str, service: Str, proto: Str) !*Session {
        const a = c.gpa;
        if (!@import("refs.zig").boolean(c.env.get("GIT_SMART_HTTP"), true)) return error.DumbHttpUnsupported;
        const self = try a.create(Session);
        const follow = cfg.get("http", "followRedirects") orelse "initial";
        self.* = .{
            .c = c,
            .cfg = cfg,
            .cred = try @import("net_credential.zig").Credential.url(c, url, false),
            .client = .{ .allocator = std.heap.smp_allocator, .io = c.io },
            .base = std.mem.trimEnd(u8, url, "/"),
            .service = service,
            .request = .init(a),
            .redirect = eq(follow, "initial") or @import("refs.zig").boolean(follow, false),
        };
        errdefer self.client.deinit();
        try Session.trustFromConfig(c, cfg, &self.client);
        for (cfg.entries.items) |entry| {
            if (!std.ascii.eqlIgnoreCase(entry.section, "http") or !std.ascii.eqlIgnoreCase(entry.key, "extraheader")) continue;
            if (entry.value.len == 0) {
                self.headers.clearRetainingCapacity();
                continue;
            }
            const i = std.mem.indexOfScalar(u8, entry.value, ':') orelse return error.InvalidHeader;
            if (i == 0 or std.mem.indexOfAny(u8, entry.value, "\r\n") != null) return error.InvalidHeader;
            try self.headers.append(a, .{ .name = entry.value[0..i], .value = std.mem.trimStart(u8, entry.value[i + 1 ..], " \t") });
        }
        if (proto.len != 0) try self.headers.append(a, .{ .name = "Git-Protocol", .value = proto });
        try self.exchange(null);
        if (std.mem.startsWith(u8, self.response.buffered()[@min(4, self.response.bufferedLen())..], "# service=")) {
            var buf: [pkt.max]u8 = undefined;
            const header = try pkt.read(&self.response, &buf);
            if (header != .data or !eq(header.data, fmt(c, "# service={s}\n", .{service})) or try pkt.read(&self.response, &buf) != .flush) return error.BadAdvertisement;
        }
        return self;
    }

    /// Like git, `GIT_SSL_CAINFO`/`http.sslCAInfo` (a PEM file) and
    /// `GIT_SSL_CAPATH`/`http.sslCAPath` (a directory) replace the system
    /// roots; the environment wins over the configuration. Setting
    /// `client.now` makes std skip its own system rescan. Turning
    /// verification off is not supported: it fails instead of silently
    /// verifying against other roots.
    fn trustFromConfig(c: *Ctx, cfg: *const Config, client: *Client) !void {
        const verify = c.env.get("GIT_SSL_NO_VERIFY") == null and @import("refs.zig").boolean(cfg.get("http", "sslVerify"), true);
        if (!verify) return error.SslVerifyDisabledUnsupported;
        const info = c.env.get("GIT_SSL_CAINFO") orelse cfg.get("http", "sslCAInfo");
        const path = c.env.get("GIT_SSL_CAPATH") orelse cfg.get("http", "sslCAPath");
        if (info == null and path == null) return;
        const now = std.Io.Clock.real.now(c.io);
        const gpa = client.allocator;
        if (info) |file| try client.ca_bundle.addCertsFromFilePath(gpa, c.io, now, cwd(), file);
        if (path) |dir| try client.ca_bundle.addCertsFromDirPath(gpa, c.io, cwd(), dir);
        client.now = now;
    }

    fn cwd() std.Io.Dir {
        return std.Io.Dir.cwd();
    }

    pub fn post(self: *Session) !void {
        try self.exchange(self.request.written());
        self.request.writer.end = 0;
    }
    fn exchange(self: *Session, payload: ?[]u8) !void {
        const c = self.c;
        const get = payload == null;
        const suffix = if (get) fmt(c, "/info/refs?service={s}", .{self.service}) else fmt(c, "/{s}", .{self.service});
        const expected = fmt(c, "application/x-{s}-{s}", .{ self.service, if (get) @as(Str, "advertisement") else "result" });
        for (0..6) |_| {
            var uri = try std.Uri.parse(fmt(c, "{s}{s}", .{ self.base, suffix }));
            uri.user = null;
            uri.password = null;
            var req = try self.client.request(if (get) .GET else .POST, uri, .{
                .keep_alive = false,
                .redirect_behavior = .unhandled,
                .extra_headers = self.headers.items,
                .headers = .{ .authorization = if (self.authorization) |auth| .{ .override = auth } else .omit, .content_type = if (get) .omit else .{ .override = fmt(c, "application/x-{s}-request", .{self.service}) }, .accept_encoding = .{ .override = "identity" } },
            });
            defer req.deinit();
            if (payload) |data| try req.sendBodyComplete(data) else try req.sendBodiless();
            var res = try req.receiveHead(&.{});
            switch (res.head.status) {
                .ok => {},
                .moved_permanently, .found, .temporary_redirect, .permanent_redirect => {
                    if (!get or !self.redirect) return error.RedirectDenied;
                    const location = res.head.location orelse return error.BadRedirect;
                    if (location.len > 8192 or !std.mem.endsWith(u8, location, suffix)) return error.BadRedirect;
                    var buffer = try c.gpa.alloc(u8, 16384);
                    @memcpy(buffer[0..location.len], location);
                    const next = try uri.resolveInPlace(location.len, &buffer);
                    // Keep credentials, custom headers and POSTs on the original origin.
                    if (!eq(uri.scheme, next.scheme) or uri.port != next.port or !std.ascii.eqlIgnoreCase((try uri.getHostAlloc(c.gpa)).bytes, (try next.getHostAlloc(c.gpa)).bytes)) return error.RedirectDenied;
                    const target = fmt(c, "{f}", .{next});
                    if (!std.mem.endsWith(u8, target, suffix)) return error.BadRedirect;
                    self.base = target[0 .. target.len - suffix.len];
                    continue;
                },
                .unauthorized => {
                    if (self.authorization != null) {
                        try self.cred.action(c, self.cfg, "erase");
                        return error.AuthenticationFailed;
                    }
                    var it = res.head.iterateHeaders();
                    while (it.next()) |h| {
                        if (std.ascii.eqlIgnoreCase(h.name, "WWW-Authenticate")) try self.cred.auth.append(c.gpa, try c.gpa.dupe(u8, h.value));
                    }
                    try self.cred.action(c, self.cfg, "get");
                    const pair = fmt(c, "{s}:{s}", .{ self.cred.username.?, self.cred.password.? });
                    self.authorization = fmt(c, "Basic {b64}", .{pair});
                    continue;
                },
                else => return error.HttpFailure,
            }
            if (!eq(std.mem.sliceTo(res.head.content_type orelse "", ';'), expected)) return error.BadContentType;
            if (self.authorization != null and !self.approved) {
                try self.cred.action(c, self.cfg, "store");
                self.approved = true;
            }
            var transfer: [8192]u8 = undefined;
            const r = res.reader(&transfer);
            self.response = .fixed(try r.allocRemaining(c.gpa, .limited(128 * 1024 * 1024)));
            return;
        }
        return error.RedirectLoop;
    }
};
