//! Adapt helper streams to the existing smart protocol client.
const std = @import("std");
const net = @import("net.zig");
const t = @import("transport.zig");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;

pub fn endpoint(scheme: Str, url: Str, path: Str) !net.Endpoint {
    if (scheme.len == 0 or !std.ascii.isAlphabetic(scheme[0])) return error.BadPath;
    for (scheme) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "+.-", ch) == null) return error.BadPath;
    if (std.mem.indexOfAny(u8, path, "\r\n") != null) return error.BadPath;
    return .{ .scheme = scheme, .path = path, .helper_url = url };
}

pub fn open(c: *Ctx, ep: net.Endpoint, service: Str, env: *std.process.Environ.Map) !net.Connection {
    if (t.eq(ep.scheme, "fd")) {
        // remote-fd hands over POSIX file descriptors; Windows has handles instead.
        if (@import("builtin").os.tag == .windows) return error.Unsupported;
        var nums = std.mem.splitScalar(u8, std.mem.sliceTo(ep.path, '/'), ',');
        const input = try std.fmt.parseInt(u31, nums.next().?, 10);
        const output = if (nums.next()) |num| try std.fmt.parseInt(u31, num, 10) else input;
        if (nums.next() != null) return error.BadPath;
        const r = try c.gpa.create(std.Io.File.Reader);
        const w = try c.gpa.create(std.Io.File.Writer);
        const in: std.Io.File = .{ .handle = input, .flags = .{ .nonblocking = false } };
        const out: std.Io.File = .{ .handle = output, .flags = .{ .nonblocking = false } };
        r.* = in.readerStreaming(c.io, try c.gpa.alloc(u8, 8192));
        w.* = out.writerStreaming(c.io, try c.gpa.alloc(u8, 8192));
        return .{ .c = c, .r = &r.interface, .w = &w.interface, .borrowed = true };
    }
    const full = t.fmt(c, "git-{s}", .{service});
    if (t.eq(ep.scheme, "ext")) {
        try env.put("GIT_EXT_SERVICE", full);
        try env.put("GIT_EXT_SERVICE_NOPREFIX", service);
        var args: std.ArrayList(Str) = .empty;
        var repo: ?Str = null;
        var host: ?Str = null;
        var rest = ep.path;
        while (rest.len > 0) {
            var arg: std.Io.Writer.Allocating = .init(c.gpa);
            const special = t.starts(rest, "%G") or t.starts(rest, "%V");
            const kind = if (special) rest[1] else 0;
            if (special) rest = rest[2..];
            while (rest.len > 0 and rest[0] != ' ') {
                const ch = rest[0];
                rest = rest[1..];
                if (ch != '%') {
                    try arg.writer.writeByte(ch);
                    continue;
                }
                if (rest.len == 0) return error.BadPath;
                switch (rest[0]) {
                    's' => try arg.writer.writeAll(service),
                    'S' => try arg.writer.writeAll(full),
                    '%', ' ' => try arg.writer.writeByte(rest[0]),
                    else => return error.BadPath,
                }
                rest = rest[1..];
            }
            switch (kind) {
                'G' => repo = arg.written(),
                'V' => host = arg.written(),
                else => try args.append(c.gpa, arg.written()),
            }
            rest = std.mem.trimStart(u8, rest, " ");
        }
        if (args.items.len == 0 or args.items[0].len == 0) return error.BadPath;
        var conn = try net.Connection.pipes(c, args.items, env);
        errdefer conn.close();
        if (repo) |path| {
            const suffix = if (host) |h| t.fmt(c, "host={s}\x00", .{h}) else "";
            try @import("pktline.zig").write(conn.w, t.fmt(c, "{s} {s}\x00{s}", .{ full, path, suffix }));
            try conn.w.flush();
        }
        return conn;
    }
    const exe = t.fmt(c, "git-remote-{s}", .{ep.scheme});
    var conn = try net.Connection.pipes(c, &.{ exe, ep.helper_url.?, ep.path }, env);
    errdefer conn.close();
    try conn.w.writeAll("capabilities\n");
    try conn.w.flush();
    var connect = false;
    while (try conn.r.takeDelimiter('\n')) |cap| {
        if (cap.len == 0) break;
        if (t.eq(cap, "connect") or t.eq(cap, "*connect")) connect = true else if (cap[0] == '*') return error.UnsupportedTransport;
    } else return error.RemoteFailure;
    if (!connect) return error.UnsupportedTransport;
    try conn.w.print("connect {s}\n", .{full});
    try conn.w.flush();
    if ((try conn.r.takeDelimiter('\n') orelse return error.RemoteFailure).len != 0) return error.UnsupportedTransport;
    return conn;
}
