//! Read-only FTP and implicit FTPS, using passive binary transfers.
//! EPSV only supplies a port. Never accept a second host from the server.
const std = @import("std");
const mem = std.mem;
const Client = std.http.Client;
const Conn = Client.Connection;
const Str = []const u8;
const Ctx = @import("main.zig").Ctx;
const Config = @import("config.zig").Config;
const t = @import("transport.zig");
const eq = t.eq;

pub fn matches(url: Str) bool {
    return t.starts(url, "ftp://") or t.starts(url, "ftps://");
}

fn reply(control: *Conn) !Str {
    const r = control.reader();
    const first = try r.takeDelimiter('\n') orelse return error.MissingReply;
    if (first.len < 4) return error.InvalidReply;
    if (first[3] == ' ') return first;
    if (first[3] != '-') return error.InvalidReply;
    const code = first[0..3].*;
    while (try r.takeDelimiter('\n')) |line| {
        if (line.len >= 4 and line[3] == ' ' and t.starts(line, &code)) return line;
    }
    return error.MissingReply;
}

fn command(control: *Conn, text: Str) !Str {
    if (mem.indexOfAny(u8, text, "\x00\r\n") != null) return error.BadPath;
    try control.writer().print("{s}\r\n", .{text});
    try control.flush();
    return reply(control);
}

fn expect(line: Str, code: Str) !void {
    if (!t.starts(line, code)) return error.FtpFailure;
}

pub fn read(c: *Ctx, cfg: *const Config, url: Str) !Str {
    const uri = try std.Uri.parse(url);
    const host = try uri.getHostAlloc(c.gpa);
    const tls = eq(uri.scheme, "ftps");
    const ep = @import("net.zig").Endpoint{ .scheme = uri.scheme, .path = url };
    ep.check(c, cfg);
    var client: Client = .{ .allocator = std.heap.smp_allocator, .io = c.io };
    defer client.deinit();
    if (tls) {
        const now = std.Io.Clock.real.now(c.io);
        try client.ca_bundle.rescan(client.allocator, c.io, now);
        client.now = now;
    }
    const protocol: Client.Protocol = if (tls) .tls else .plain;
    const ctrl = try client.connectTcp(host, uri.port orelse if (tls) @as(u16, 990) else 21, protocol);
    try expect(try reply(ctrl), "220");
    const user = if (uri.user) |u| try u.toRawMaybeAlloc(c.gpa) else "anonymous";
    const login = try command(ctrl, t.fmt(c, "USER {s}", .{user}));
    if (t.starts(login, "331")) {
        const pass = if (uri.password) |p| try p.toRawMaybeAlloc(c.gpa) else "anonymous@";
        try expect(try command(ctrl, t.fmt(c, "PASS {s}", .{pass})), "230");
    } else try expect(login, "230");
    if (tls) {
        try expect(try command(ctrl, "PBSZ 0"), "200");
        try expect(try command(ctrl, "PROT P"), "200");
    }
    try expect(try command(ctrl, "TYPE I"), "200");
    const passive = try command(ctrl, "EPSV");
    try expect(passive, "229");
    const start = (mem.indexOfScalar(u8, passive, '(') orelse return error.InvalidReply) + 1;
    const tuple = mem.sliceTo(passive[start..], ')');
    if (tuple.len < 5 or tuple[0] != tuple[1] or tuple[0] != tuple[2] or tuple[0] != tuple[tuple.len - 1]) return error.InvalidReply;
    const port = try std.fmt.parseInt(u16, tuple[3 .. tuple.len - 1], 10);
    if (port == 0) return error.InvalidReply;
    const path = try uri.path.toRawMaybeAlloc(c.gpa);
    if (mem.indexOfAny(u8, path, "\x00\r\n") != null or !t.starts(path, "/")) return error.BadPath;
    // Send RETR before starting the TLS data handshake. Some servers do
    // not start TLS on the passive socket until they have received RETR.
    try ctrl.writer().print("RETR {s}\r\n", .{path[1..]});
    try ctrl.flush();
    const data = try client.connectTcp(host, port, protocol);
    const ready = try reply(ctrl);
    if (!t.starts(ready, "125")) try expect(ready, "150");
    const bytes = try data.reader().allocRemaining(c.gpa, .limited(128 * 1024 * 1024));
    data.closing = true;
    client.connection_pool.release(data, c.io);
    try expect(try reply(ctrl), "226");
    return bytes;
}

pub fn list(c: *Ctx, cfg: *const Config, url: Str, object_format: bool) !void {
    const root = mem.trimEnd(u8, url, "/");
    const data = try read(c, cfg, t.fmt(c, "{s}/info/refs", .{root}));
    const head = mem.trimEnd(u8, try read(c, cfg, t.fmt(c, "{s}/HEAD", .{root})), "\r\n");
    const algo: @import("object.zig").Algo = if (mem.sliceTo(data, '\t').len == 64) .sha256 else .sha1;
    if (object_format) try c.out.print(":object-format {s}\n", .{@tagName(algo)});
    if (t.starts(head, "ref: ") and @import("refs.zig").valid(head[5..], false, false)) {
        try c.out.print("@{s} HEAD\n", .{head[5..]});
    } else if (@import("object.zig").Oid.parseHex(algo, head)) |_| {
        try c.out.print("{s} HEAD\n", .{head});
    } else |_| {}
    var lines = mem.tokenizeAny(u8, data, "\r\n");
    while (lines.next()) |line| {
        const id = mem.sliceTo(line, '\t');
        _ = try @import("object.zig").Oid.parseHex(algo, id);
        if (id.len == line.len) return error.BadRef;
        const ref = line[id.len + 1 ..];
        const plain = if (mem.endsWith(u8, ref, "^{}")) ref[0 .. ref.len - 3] else ref;
        if (!@import("refs.zig").valid(plain, false, false)) return error.BadRef;
        try c.out.print("{s} {s}\n", .{ id, ref });
    }
    try c.out.writeByte('\n');
}
