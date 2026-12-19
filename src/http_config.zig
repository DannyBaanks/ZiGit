//! Per-URL HTTP configuration matching (`http.<url>.*`) and proxy resolution.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Config = @import("config.zig").Config;
const refs = @import("refs.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub const ParsedUrl = struct {
    scheme: Str,
    user: ?Str,
    host: Str,
    port: u16,
    path: Str, // normalized: no trailing '/', empty for root
    wildcard: bool = false,
};

pub fn defaultPort(scheme: Str) u16 {
    if (std.ascii.eqlIgnoreCase(scheme, "https")) return 443;
    if (std.ascii.eqlIgnoreCase(scheme, "http")) return 80;
    return 0;
}

pub fn parseUrl(raw: Str, allow_wildcard: bool) ?ParsedUrl {
    const sep = std.mem.indexOf(u8, raw, "://") orelse return null;
    if (sep == 0) return null;
    const scheme = raw[0..sep];
    const rest = raw[sep + 3 ..];
    const path_start = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    var authority = rest[0..path_start];
    const path_part = if (path_start < rest.len and rest[path_start] == '/')
        std.mem.sliceTo(std.mem.sliceTo(rest[path_start..], '?'), '#')
    else
        "";
    const path = std.mem.trimEnd(u8, path_part, "/");

    var user: ?Str = null;
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        const userinfo = authority[0..at];
        user = std.mem.sliceTo(userinfo, ':');
        authority = authority[at + 1 ..];
    }

    var host = authority;
    var port: u16 = defaultPort(scheme);
    if (std.mem.startsWith(u8, host, "[")) {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return null;
        const inner = host[1..close];
        const after = host[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return null;
            port = std.fmt.parseInt(u16, after[1..], 10) catch return null;
        }
        host = inner;
    } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| {
        port = std.fmt.parseInt(u16, host[colon + 1 ..], 10) catch return null;
        host = host[0..colon];
    }
    if (host.len == 0) return null;

    var wildcard = false;
    if (allow_wildcard and std.mem.startsWith(u8, host, "*.")) {
        wildcard = true;
        host = host[1..]; // keep leading '.' for suffix match
        if (host.len <= 1) return null;
    } else if (std.mem.indexOfScalar(u8, host, '*') != null) {
        return null;
    }

    return .{
        .scheme = scheme,
        .user = user,
        .host = host,
        .port = port,
        .path = path,
        .wildcard = wildcard,
    };
}

pub const MatchScore = struct {
    has_url: bool = false,
    exact_host: bool = false,
    host_len: usize = 0,
    path_len: usize = 0,
    user_matched: bool = false,

    pub fn betterOrEqual(self: MatchScore, other: MatchScore) bool {
        if (self.has_url != other.has_url) return self.has_url;
        if (self.exact_host != other.exact_host) return self.exact_host;
        if (self.host_len != other.host_len) return self.host_len > other.host_len;
        if (self.path_len != other.path_len) return self.path_len > other.path_len;
        if (self.user_matched != other.user_matched) return self.user_matched;
        return true; // tie: later config entry wins
    }
};

pub fn matchSection(section: Str, target: ?ParsedUrl) ?MatchScore {
    if (std.ascii.eqlIgnoreCase(section, "http")) return .{};
    if (section.len <= 5 or !std.ascii.eqlIgnoreCase(section[0..5], "http.")) return null;
    const t = target orelse return null;
    const pat = parseUrl(section[5..], true) orelse return null;

    if (!std.ascii.eqlIgnoreCase(pat.scheme, t.scheme)) return null;
    if (pat.port != t.port) return null;

    if (pat.wildcard) {
        // pat.host is ".example.com"
        if (t.host.len <= pat.host.len) return null;
        if (!std.ascii.endsWithIgnoreCase(t.host, pat.host)) return null;
    } else {
        if (!std.ascii.eqlIgnoreCase(pat.host, t.host)) return null;
    }

    var user_matched = false;
    if (pat.user) |pu| {
        const tu = t.user orelse return null;
        if (!std.mem.eql(u8, pu, tu)) return null;
        user_matched = true;
    }

    if (pat.path.len > 0) {
        if (!std.mem.startsWith(u8, t.path, pat.path)) return null;
        if (t.path.len > pat.path.len and t.path[pat.path.len] != '/') return null;
    }

    return .{
        .has_url = true,
        .exact_host = !pat.wildcard,
        .host_len = pat.host.len,
        .path_len = pat.path.len,
        .user_matched = user_matched,
    };
}

/// Look up `http.<key>` or the most specific matching `http.<url>.<key>`.
pub fn get(cfg: *const Config, url: Str, key: Str) ?Str {
    const target = parseUrl(url, false);
    var best_score: ?MatchScore = null;
    var best_val: ?Str = null;
    for (cfg.entries.items) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.key, key)) continue;
        const score = matchSection(entry.section, target) orelse continue;
        if (best_score == null or score.betterOrEqual(best_score.?)) {
            best_score = score;
            best_val = entry.value;
        }
    }
    return best_val;
}

pub fn getBool(cfg: *const Config, url: Str, key: Str, default: bool) bool {
    const target = parseUrl(url, false);
    var best_score: ?MatchScore = null;
    var best_val: ?bool = null;
    for (cfg.entries.items) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.key, key)) continue;
        const score = matchSection(entry.section, target) orelse continue;
        if (best_score == null or score.betterOrEqual(best_score.?)) {
            best_score = score;
            best_val = if (entry.implicit) true else refs.boolean(entry.value, default);
        }
    }
    return best_val orelse default;
}

/// Collect `http.extraHeader` / `http.<url>.extraHeader` entries matching `url`.
pub fn collectExtraHeaders(a: Allocator, cfg: *const Config, url: Str, out: *std.ArrayList(std.http.Header)) !void {
    const target = parseUrl(url, false);
    for (cfg.entries.items) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.key, "extraheader")) continue;
        if (matchSection(entry.section, target) == null) continue;
        if (entry.value.len == 0) {
            out.clearRetainingCapacity();
            continue;
        }
        const i = std.mem.indexOfScalar(u8, entry.value, ':') orelse return error.InvalidHeader;
        if (i == 0 or std.mem.indexOfAny(u8, entry.value, "\r\n\x00") != null) return error.InvalidHeader;
        try out.append(a, .{
            .name = entry.value[0..i],
            .value = std.mem.trimStart(u8, entry.value[i + 1 ..], " \t"),
        });
    }
}

fn matchesPort(text: Str, port: u16) bool {
    for (text) |ch| if (!std.ascii.isDigit(ch)) return false;
    return (std.fmt.parseInt(u16, text, 10) catch return false) == port;
}

pub fn noProxyMatches(no_proxy: Str, host: Str, port: u16) bool {
    var it = std.mem.splitScalar(u8, no_proxy, ',');
    while (it.next()) |raw_item| {
        var item = std.mem.trim(u8, raw_item, " \t");
        if (item.len == 0) continue;
        if (std.mem.eql(u8, item, "*")) return true;

        // An invalid port is not a wildcard. parseInt also accepts signs
        // and digit separators, which are not part of a URI port.
        if (std.mem.startsWith(u8, item, "[")) {
            const close = std.mem.indexOfScalar(u8, item, ']') orelse continue;
            const after = item[close + 1 ..];
            if (after.len > 0 and (after[0] != ':' or !matchesPort(after[1..], port))) continue;
            item = item[1..close];
        } else if (std.mem.indexOfScalar(u8, item, ':')) |colon| {
            if (std.mem.lastIndexOfScalar(u8, item, ':') == colon) {
                if (!matchesPort(item[colon + 1 ..], port)) continue;
                item = item[0..colon];
            }
        }

        const clean = std.mem.trimStart(u8, item, ".");
        if (clean.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(host, clean)) return true;
        if (host.len > clean.len and std.ascii.endsWithIgnoreCase(host, clean) and host[host.len - clean.len - 1] == '.') {
            return true;
        }
    }
    return false;
}

/// Resolve the proxy URL to use for `target_url`, or null if direct connection.
pub fn resolveProxy(c: *Ctx, cfg: *const Config, target_url: Str) ?Str {
    const target = parseUrl(target_url, false);
    if (get(cfg, target_url, "proxy")) |configured| {
        if (configured.len == 0) return null; // empty http.proxy disables proxy
        return configured;
    }
    if (target) |t| {
        const no_proxy = c.env.get("no_proxy") orelse c.env.get("NO_PROXY");
        if (no_proxy) |np| if (noProxyMatches(np, t.host, t.port)) return null;
        const is_https = std.ascii.eqlIgnoreCase(t.scheme, "https");
        const names: []const Str = if (is_https)
            &.{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" }
        else
            &.{ "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" };
        for (names) |name| {
            if (c.env.get(name)) |v| if (v.len > 0) return v;
        }
    }
    return null;
}

/// Build a `std.http.Client.Proxy` from a proxy URL string.
pub fn parseClientProxy(a: Allocator, raw: Str) !*std.http.Client.Proxy {
    const with_scheme = if (std.mem.indexOf(u8, raw, "://") != null)
        raw
    else
        try std.fmt.allocPrint(a, "http://{s}", .{raw});
    const uri = try std.Uri.parse(with_scheme);
    const protocol = std.http.Client.Protocol.fromUri(uri) orelse return error.UnsupportedProxyScheme;
    // TLS to the proxy itself is not implemented; refuse instead of sending CONNECT and credentials in clear text.
    if (protocol == .tls) return error.UnsupportedProxyScheme;
    const raw_host = try uri.getHostAlloc(a);
    const authorization: ?Str = if (uri.user != null or uri.password != null) blk: {
        const buf = try a.alloc(u8, std.http.Client.basic_authorization.valueLengthFromUri(uri));
        _ = std.http.Client.basic_authorization.value(uri, buf);
        break :blk buf;
    } else null;
    const port: u16 = uri.port orelse switch (protocol) {
        .plain => 80,
        .tls => 443,
    };
    const proxy = try a.create(std.http.Client.Proxy);
    proxy.* = .{
        .protocol = protocol,
        .host = raw_host,
        .authorization = authorization,
        .port = port,
        .supports_connect = true,
    };
    return proxy;
}

test "urlmatch specificity and wildcards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try @import("config.zig").parse(a,
        \\[http]
        \\    proxy = http://global:8080
        \\[http "https://*.example.com"]
        \\    proxy = http://wild:8080
        \\[http "https://a.example.com"]
        \\    proxy = http://exact:8080
        \\[http "https://a.example.com/repo"]
        \\    proxy = http://path:8080
        \\[http "https://alice@a.example.com/repo"]
        \\    proxy = http://user:8080
        \\
    );
    defer cfg.deinit(a);
    try std.testing.expectEqualStrings("http://global:8080", get(&cfg, "http://other.org/x", "proxy").?);
    try std.testing.expectEqualStrings("http://wild:8080", get(&cfg, "https://b.example.com/x", "proxy").?);
    try std.testing.expectEqualStrings("http://exact:8080", get(&cfg, "https://a.example.com/other", "proxy").?);
    try std.testing.expectEqualStrings("http://path:8080", get(&cfg, "https://a.example.com/repo/sub", "proxy").?);
    try std.testing.expectEqualStrings("http://exact:8080", get(&cfg, "https://a.example.com/repo2", "proxy").?);
    try std.testing.expectEqualStrings("http://user:8080", get(&cfg, "https://alice@a.example.com/repo/sub", "proxy").?);
}

test "no_proxy matching" {
    try std.testing.expect(noProxyMatches("localhost,127.0.0.1,.example.com", "127.0.0.1", 8080));
    try std.testing.expect(noProxyMatches("localhost,127.0.0.1,.example.com", "sub.example.com", 443));
    try std.testing.expect(noProxyMatches("localhost,127.0.0.1,.example.com", "example.com", 443));
    try std.testing.expect(!noProxyMatches("localhost,127.0.0.1,.example.com", "notexample.com", 443));
    try std.testing.expect(noProxyMatches("127.0.0.1:8080", "127.0.0.1", 8080));
    try std.testing.expect(!noProxyMatches("127.0.0.1:8080", "127.0.0.1", 9090));
    for ([_]Str{ "host:", "host:bad", "host:65536", "host:+80", "host:8_0" }) |item|
        try std.testing.expect(!noProxyMatches(item, "host", 80));
    try std.testing.expect(!noProxyMatches("[::1]:bad,[::1]junk", "::1", 443));
    try std.testing.expect(noProxyMatches("host:bad,host", "host", 80));
    try std.testing.expect(noProxyMatches("*", "anything.org", 80));
}

test "parseClientProxy accepts host:port without scheme" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p1 = try parseClientProxy(a, "localhost:8080");
    try std.testing.expectEqualStrings("localhost", p1.host.bytes);
    try std.testing.expectEqual(@as(u16, 8080), p1.port);
    try std.testing.expect(p1.authorization == null);
    const p2 = try parseClientProxy(a, "u:p@127.0.0.1:3128");
    try std.testing.expectEqualStrings("127.0.0.1", p2.host.bytes);
    try std.testing.expectEqual(@as(u16, 3128), p2.port);
    try std.testing.expect(p2.authorization != null);
}
