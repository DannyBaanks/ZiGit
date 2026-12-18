//! Smart and dumb HTTP transport session (discovery + RPC or static object walk).
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Config = @import("config.zig").Config;
const o = @import("object.zig");
const t = @import("transport.zig");
const pkt = @import("pktline.zig");
const http_client = @import("http_client.zig");
const http_dumb = @import("http_dumb.zig");
const eq = t.eq;
const starts = t.starts;
const fmt = t.fmt;
const Str = []const u8;

pub const Session = struct {
    c: *Ctx,
    http: http_client.HttpClient,
    /// Exposed for `net.Connection.close()` which calls `session.client.deinit()`.
    client: CleanupHandle,
    base: Str,
    service: Str,
    proto: Str,
    response: std.Io.Reader = undefined,
    request: std.Io.Writer.Allocating,
    dumb: bool = false,
    algo: o.Algo = .sha1,

    pub const CleanupHandle = struct {
        session: *Session,
        pub fn deinit(self: *CleanupHandle) void {
            self.session.http.deinit();
        }
    };

    pub fn open(c: *Ctx, cfg: *const Config, url: Str, service: Str, proto: Str) !*Session {
        const a = c.gpa;
        const allow_smart = @import("refs.zig").boolean(c.env.get("GIT_SMART_HTTP"), true);
        const self = try a.create(Session);
        self.* = .{
            .c = c,
            .http = try http_client.HttpClient.init(c, cfg, url),
            .client = .{ .session = self },
            .base = std.mem.trimEnd(u8, url, "/"),
            .service = service,
            .proto = proto,
            .request = .init(a),
        };
        errdefer self.http.deinit();

        try self.discover(allow_smart);
        return self;
    }

    fn discover(self: *Session, allow_smart: bool) !void {
        const c = self.c;
        const a = c.gpa;
        const suffix = if (allow_smart) fmt(c, "/info/refs?service={s}", .{self.service}) else "/info/refs";
        const expected = fmt(c, "application/x-{s}-advertisement", .{self.service});

        var req_headers: std.ArrayList(http_client.Header) = .empty;
        if (allow_smart and self.proto.len != 0) {
            try req_headers.append(a, .{ .name = "Git-Protocol", .value = self.proto });
        }

        for (0..6) |_| {
            const full_url = fmt(c, "{s}{s}", .{ self.base, suffix });
            const res = try self.http.send("GET", full_url, null, req_headers.items, null, true);
            switch (res.status) {
                200 => {
                    const ct = std.mem.sliceTo(res.content_type orelse "", ';');
                    const is_smart = allow_smart and eq(ct, expected);
                    if (is_smart) {
                        self.response = .fixed(res.body);
                        if (std.mem.startsWith(u8, self.response.buffered()[@min(4, self.response.bufferedLen())..], "# service=")) {
                            var buf: [pkt.max]u8 = undefined;
                            const header = try pkt.read(&self.response, &buf);
                            if (header != .data or !eq(header.data, fmt(c, "# service={s}\n", .{self.service})) or try pkt.read(&self.response, &buf) != .flush) {
                                return error.BadAdvertisement;
                            }
                        }
                        return;
                    }
                    // Fallback to dumb HTTP (only supported for upload-pack / read operations;
                    // dumb push uses WebDAV `git http-push`).
                    if (eq(self.service, "git-receive-pack")) return error.DumbHttpPushUnsupported;
                    self.dumb = true;
                    const disc = try http_dumb.discover(c, &self.http, self.base, res.body);
                    self.algo = disc.algo;
                    var adv: std.Io.Writer.Allocating = .init(a);
                    try http_dumb.writeAdvertisement(c, &disc, &adv.writer);
                    self.response = .fixed(adv.written());
                    return;
                },
                301, 302, 307, 308 => {
                    if (!self.http.follow_redirects) return error.RedirectDenied;
                    const location = res.location orelse return error.BadRedirect;
                    if (location.len > 8192 or !std.mem.endsWith(u8, location, suffix)) return error.BadRedirect;
                    const uri = try std.Uri.parse(full_url);
                    var buffer = try a.alloc(u8, 16384);
                    @memcpy(buffer[0..location.len], location);
                    const next = try uri.resolveInPlace(location.len, &buffer);
                    // Keep credentials, custom headers and POSTs on the original origin.
                    if (!eq(uri.scheme, next.scheme) or uri.port != next.port or !std.ascii.eqlIgnoreCase((try uri.getHostAlloc(a)).bytes, (try next.getHostAlloc(a)).bytes)) {
                        return error.RedirectDenied;
                    }
                    const target = fmt(c, "{f}", .{next});
                    if (!std.mem.endsWith(u8, target, suffix)) return error.BadRedirect;
                    self.base = target[0 .. target.len - suffix.len];
                    continue;
                },
                else => return error.HttpFailure,
            }
        }
        return error.RedirectLoop;
    }

    pub fn post(self: *Session) !void {
        const payload = self.request.written();
        if (self.dumb) {
            try self.postDumb(payload);
            self.request.writer.end = 0;
            return;
        }
        try self.postSmart(payload);
        self.request.writer.end = 0;
    }

    fn postSmart(self: *Session, payload: []const u8) !void {
        const c = self.c;
        const a = c.gpa;
        const suffix = fmt(c, "/{s}", .{self.service});
        const expected = fmt(c, "application/x-{s}-result", .{self.service});
        const req_ct = fmt(c, "application/x-{s}-request", .{self.service});

        var req_headers: std.ArrayList(http_client.Header) = .empty;
        if (self.proto.len != 0) {
            try req_headers.append(a, .{ .name = "Git-Protocol", .value = self.proto });
        }

        const full_url = fmt(c, "{s}{s}", .{ self.base, suffix });
        const res = try self.http.send("POST", full_url, req_ct, req_headers.items, payload, true);
        if (res.status != 200) {
            if (res.status == 301 or res.status == 302 or res.status == 307 or res.status == 308) return error.RedirectDenied;
            return error.HttpFailure;
        }
        if (!eq(std.mem.sliceTo(res.content_type orelse "", ';'), expected)) return error.BadContentType;
        self.response = .fixed(res.body);
    }

    fn postDumb(self: *Session, payload: []const u8) !void {
        const c = self.c;
        const a = c.gpa;
        var wants: std.ArrayList(o.Oid) = .empty;
        var haves: std.ArrayList(o.Oid) = .empty;

        var reader = std.Io.Reader.fixed(payload);
        var buf: [pkt.max]u8 = undefined;
        while (true) {
            const p = pkt.read(&reader, &buf) catch break;
            switch (p) {
                .flush, .delim, .end => continue,
                .data => |raw| {
                    const line = std.mem.trimEnd(u8, raw, "\r\n");
                    if (starts(line, "want ")) {
                        var it = std.mem.tokenizeScalar(u8, line[5..], ' ');
                        const hex_id = it.next() orelse continue;
                        try wants.append(a, try o.Oid.parseHex(self.algo, hex_id));
                    } else if (starts(line, "have ")) {
                        const hex_id = std.mem.trim(u8, line[5..], " ");
                        try haves.append(a, try o.Oid.parseHex(self.algo, hex_id));
                    }
                },
                .failure => return error.BadPacket,
            }
        }

        var fetcher = try http_dumb.Fetcher.init(c, &self.http, self.base, self.algo, null);
        try fetcher.walk(wants.items, haves.items, true, true);
        var out: std.Io.Writer.Allocating = .init(a);
        try fetcher.writeSidebandResponse(&out.writer);
        self.response = .fixed(out.written());
    }
};
