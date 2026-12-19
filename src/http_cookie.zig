//! Netscape/curl cookie jar support (`http.cookieFile`, `http.saveCookies`).
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub const Cookie = struct {
    domain: Str,
    include_subdomains: bool,
    path: Str,
    secure: bool,
    http_only: bool,
    expires: i64, // 0 means session cookie
    name: Str,
    value: Str,
};

pub const Jar = struct {
    cookies: std.ArrayList(Cookie) = .empty,
    dirty: bool = false,

    pub fn load(c: *Ctx, path: Str) !Jar {
        var jar: Jar = .{};
        const data = std.Io.Dir.cwd().readFileAlloc(c.io, path, c.gpa, .limited(4 * 1024 * 1024)) catch |e| switch (e) {
            error.FileNotFound => return jar,
            else => return e,
        };
        try jar.parseNetscape(c.gpa, data);
        return jar;
    }

    pub fn parseNetscape(self: *Jar, a: Allocator, data: Str) !void {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw_line| {
            // libcurl ends a Netscape record at the first CR or LF.
            const line = std.mem.sliceTo(raw_line, '\r');
            if (line.len == 0) continue;
            var http_only = false;
            var rest = line;
            if (std.mem.startsWith(u8, rest, "#HttpOnly_")) {
                http_only = true;
                rest = rest["#HttpOnly_".len..];
            } else if (rest[0] == '#') {
                continue;
            }
            var fields = std.mem.splitScalar(u8, rest, '\t');
            const domain_raw = fields.next() orelse continue;
            const flag_raw = fields.next() orelse continue;
            const path_raw = fields.next() orelse continue;
            const secure_raw = fields.next() orelse continue;
            const expires_raw = fields.next() orelse continue;
            const name_raw = fields.next() orelse continue;
            const value_raw = fields.rest();
            if (domain_raw.len == 0 or name_raw.len == 0) continue;
            const expires = std.fmt.parseInt(i64, std.mem.trim(u8, expires_raw, " "), 10) catch continue;
            const domain = std.mem.trimStart(u8, domain_raw, ".");
            try self.upsert(a, .{
                .domain = try std.ascii.allocLowerString(a, domain),
                .include_subdomains = std.ascii.eqlIgnoreCase(flag_raw, "TRUE") or domain_raw[0] == '.',
                .path = if (path_raw.len == 0) "/" else try a.dupe(u8, path_raw),
                .secure = std.ascii.eqlIgnoreCase(secure_raw, "TRUE"),
                .http_only = http_only,
                .expires = expires,
                .name = try a.dupe(u8, name_raw),
                .value = try a.dupe(u8, value_raw),
            });
        }
    }

    fn upsert(self: *Jar, a: Allocator, cookie: Cookie) !void {
        // These fields are stored verbatim in tab-separated records.
        for ([_]Str{ cookie.domain, cookie.path, cookie.name, cookie.value }) |field| {
            for (field) |ch| if (std.ascii.isControl(ch)) return;
        }
        for (self.cookies.items) |*existing| {
            if (std.ascii.eqlIgnoreCase(existing.domain, cookie.domain) and
                std.mem.eql(u8, existing.path, cookie.path) and
                std.mem.eql(u8, existing.name, cookie.name))
            {
                existing.* = cookie;
                return;
            }
        }
        try self.cookies.append(a, cookie);
    }

    fn domainMatches(cookie: Cookie, host: Str) bool {
        if (std.ascii.eqlIgnoreCase(host, cookie.domain)) return true;
        if (!cookie.include_subdomains) return false;
        if (host.len <= cookie.domain.len) return false;
        return std.ascii.endsWithIgnoreCase(host, cookie.domain) and host[host.len - cookie.domain.len - 1] == '.';
    }

    fn pathMatches(cookie_path: Str, req_path: Str) bool {
        if (std.mem.eql(u8, cookie_path, "/")) return true;
        const clean_c = std.mem.trimEnd(u8, cookie_path, "/");
        if (clean_c.len == 0) return true;
        if (!std.mem.startsWith(u8, req_path, clean_c)) return false;
        return req_path.len == clean_c.len or req_path[clean_c.len] == '/';
    }

    /// Build `Cookie` header value (without "Cookie: " prefix), or null if no cookies match.
    pub fn headerFor(self: *const Jar, a: Allocator, scheme: Str, host: Str, path: Str, now_sec: i64) !?Str {
        const is_https = std.ascii.eqlIgnoreCase(scheme, "https");
        const req_path = if (path.len == 0) "/" else path;
        var out: std.Io.Writer.Allocating = .init(a);
        var count: usize = 0;
        for (self.cookies.items) |ck| {
            if (ck.secure and !is_https) continue;
            if (ck.expires > 0 and ck.expires <= now_sec) continue;
            if (!domainMatches(ck, host)) continue;
            if (!pathMatches(ck.path, req_path)) continue;
            if (count > 0) try out.writer.writeAll("; ");
            try out.writer.print("{s}={s}", .{ ck.name, ck.value });
            count += 1;
        }
        if (count == 0) return null;
        return out.written();
    }

    /// Parse a single `Set-Cookie` header value and update the jar.
    pub fn ingestSetCookie(self: *Jar, a: Allocator, req_host: Str, req_path: Str, header_val: Str, now_sec: i64) !void {
        if (std.mem.indexOfAny(u8, header_val, "\r\n\x00") != null) return;
        var parts = std.mem.splitScalar(u8, header_val, ';');
        const first = std.mem.trim(u8, parts.next() orelse return, " \t");
        const eq_pos = std.mem.indexOfScalar(u8, first, '=') orelse return;
        const name = std.mem.trim(u8, first[0..eq_pos], " \t");
        const value = std.mem.trim(u8, first[eq_pos + 1 ..], " \t");
        if (name.len == 0) return;

        var domain: Str = try std.ascii.allocLowerString(a, req_host);
        var include_subdomains = false;
        var path: Str = defaultCookiePath(req_path);
        var secure = false;
        var http_only = false;
        var expires: i64 = 0;
        var has_max_age = false;

        while (parts.next()) |raw_attr| {
            const attr = std.mem.trim(u8, raw_attr, " \t");
            if (attr.len == 0) continue;
            if (std.mem.indexOfScalar(u8, attr, '=')) |i| {
                const k = std.mem.trim(u8, attr[0..i], " \t");
                const v = std.mem.trim(u8, attr[i + 1 ..], " \t");
                if (std.ascii.eqlIgnoreCase(k, "domain") and v.len > 0) {
                    const clean = std.mem.trimStart(u8, v, ".");
                    const host_is_ip = std.mem.indexOfScalar(u8, req_host, ':') != null or (req_host.len > 0 and std.ascii.isDigit(req_host[req_host.len - 1]));
                    if (clean.len > 0 and std.mem.indexOfScalar(u8, clean, '.') != null and !host_is_ip) {
                        domain = try std.ascii.allocLowerString(a, clean);
                        include_subdomains = true;
                    }
                } else if (std.ascii.eqlIgnoreCase(k, "path") and v.len > 0 and v[0] == '/') {
                    path = try a.dupe(u8, v);
                } else if (std.ascii.eqlIgnoreCase(k, "max-age")) {
                    if (std.fmt.parseInt(i64, v, 10)) |delta| {
                        expires = if (delta <= 0) 1 else now_sec +| delta;
                        has_max_age = true;
                    } else |_| {}
                } else if (std.ascii.eqlIgnoreCase(k, "expires") and !has_max_age) {
                    if (parseHttpDate(v)) |ts| expires = ts;
                }
            } else {
                if (std.ascii.eqlIgnoreCase(attr, "secure")) secure = true;
                if (std.ascii.eqlIgnoreCase(attr, "httponly")) http_only = true;
            }
        }

        // Only accept cookies for the request host or a parent domain of the request host.
        const ck: Cookie = .{
            .domain = domain,
            .include_subdomains = include_subdomains,
            .path = path,
            .secure = secure,
            .http_only = http_only,
            .expires = expires,
            .name = try a.dupe(u8, name),
            .value = try a.dupe(u8, value),
        };
        if (!domainMatches(ck, req_host)) return;
        try self.upsert(a, ck);
        self.dirty = true;
    }

    pub fn save(self: *const Jar, c: *Ctx, path: Str) !void {
        if (!self.dirty) return;
        var out: std.Io.Writer.Allocating = .init(c.gpa);
        try out.writer.writeAll("# Netscape HTTP Cookie File\n");
        const now_sec = std.Io.Clock.real.now(c.io).toSeconds();
        for (self.cookies.items) |ck| {
            if (ck.expires > 0 and ck.expires <= now_sec) continue;
            if (ck.http_only) try out.writer.writeAll("#HttpOnly_");
            if (ck.include_subdomains) try out.writer.writeByte('.');
            try out.writer.print("{s}\t{s}\t{s}\t{s}\t{d}\t{s}\t{s}\n", .{
                ck.domain,
                if (ck.include_subdomains) "TRUE" else "FALSE",
                ck.path,
                if (ck.secure) "TRUE" else "FALSE",
                ck.expires,
                ck.name,
                ck.value,
            });
        }
        const lock = try std.fmt.allocPrint(c.gpa, "{s}.lock", .{path});
        const file = try std.Io.Dir.cwd().createFile(c.io, lock, .{ .truncate = true, .permissions = @import("repo.zig").permissionsFromMode(0o600) });
        defer file.close(c.io);
        var published = false;
        defer if (!published) std.Io.Dir.cwd().deleteFile(c.io, lock) catch {};
        try file.writeStreamingAll(c.io, out.written());
        try std.Io.Dir.cwd().rename(lock, std.Io.Dir.cwd(), path, c.io);
        published = true;
    }
};

fn defaultCookiePath(req_path: Str) Str {
    if (req_path.len == 0 or req_path[0] != '/') return "/";
    const last = std.mem.lastIndexOfScalar(u8, req_path, '/') orelse return "/";
    if (last == 0) return "/";
    return req_path[0..last];
}

fn parseHttpDate(s: Str) ?i64 {
    // Supports IMF-fixdate: "Sun, 06 Nov 1994 08:49:37 GMT"
    const comma = std.mem.indexOfScalar(u8, s, ',') orelse return null;
    var it = std.mem.tokenizeAny(u8, s[comma + 1 ..], " \t-");
    const day = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    const mon_str = it.next() orelse return null;
    const year_raw = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    const year = if (year_raw < 70) year_raw + 2000 else if (year_raw < 100) year_raw + 1900 else year_raw;
    const hms = it.next() orelse return null;
    var t_it = std.mem.splitScalar(u8, hms, ':');
    const hour = std.fmt.parseInt(i64, t_it.next() orelse return null, 10) catch return null;
    const min = std.fmt.parseInt(i64, t_it.next() orelse return null, 10) catch return null;
    const sec = std.fmt.parseInt(i64, t_it.next() orelse return null, 10) catch return null;

    const months = [_]Str{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    var mon: i64 = 0;
    for (months, 1..) |m, idx| {
        if (std.ascii.eqlIgnoreCase(mon_str, m)) {
            mon = @intCast(idx);
            break;
        }
    }
    if (mon == 0) return null;
    // Civil days from 1970-01-01 (Howard Hinnant algorithm)
    const y = year - @as(i64, if (mon <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (mon + @as(i64, if (mon > 2) -3 else 9)) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return days * 86400 + hour * 3600 + min * 60 + sec;
}

test "netscape cookie parse and header generation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var jar: Jar = .{};
    try jar.parseNetscape(a, "# Netscape HTTP Cookie File\n" ++
        "127.0.0.1\tFALSE\t/\tFALSE\t0\tsess\tabc123\n" ++
        "#HttpOnly_.example.com\tTRUE\t/repo\tTRUE\t2000000000\ttok\txyz\n" ++
        "127.0.0.1\tFALSE\t/\tFALSE\t100\told\texpired\n");
    const h1 = (try jar.headerFor(a, "http", "127.0.0.1", "/repo/info/refs", 1000)).?;
    try std.testing.expectEqualStrings("sess=abc123", h1);
    const h2 = (try jar.headerFor(a, "https", "sub.example.com", "/repo/info/refs", 1000)).?;
    try std.testing.expectEqualStrings("tok=xyz", h2);
    const h3 = try jar.headerFor(a, "http", "sub.example.com", "/repo/info/refs", 1000);
    try std.testing.expect(h3 == null);
}

test "cookie records cannot inject headers or extra jar columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var jar: Jar = .{};
    try jar.parseNetscape(a, "example.org\tFALSE\t/\tFALSE\t0\tsess\tstart\rX-Injected: yes\n");
    for ([_]Str{ "x=a\tb", "x=a\r\nX: b", "x=a; Path=/a\tb", "x=a\x00b" }) |header|
        try jar.ingestSetCookie(a, "example.org", "/", header, 0);
    try std.testing.expectEqual(1, jar.cookies.items.len);
    try std.testing.expectEqualStrings("sess=start", (try jar.headerFor(a, "https", "example.org", "/", 0)).?);
}
