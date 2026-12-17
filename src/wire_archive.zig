//! upload-archive uses pkt-line arguments followed by ACK and sideband data.
//! The writer is isolated from the daemon, including on fatal archive errors.
const std = @import("std");
const Io = std.Io;
const t = @import("transport.zig");
const net = @import("net.zig");
const pkt = @import("pktline.zig");
const Ctx = @import("main.zig").Ctx;
const repo = @import("repo.zig");
const Str = []const u8;
const eq = t.eq;
const fmt = t.fmt;
const died = "git upload-archive: archiver died with error";

fn arguments(c: *Ctx, r: *Io.Reader) ![]const [:0]const u8 {
    var args: std.ArrayList([:0]const u8) = .empty;
    var buf: [pkt.max]u8 = undefined;
    var remaining: usize = 1024 * 1024;
    while (true) {
        const p = try pkt.read(r, &buf);
        if (p == .flush) return args.items;
        if (p != .data or !t.starts(p.data, "argument ") or std.mem.indexOfScalar(u8, p.data, 0) != null) return error.BadArgument;
        if (args.items.len >= 4096 or p.data.len > remaining) return error.TooLarge;
        remaining -= p.data.len;
        try args.append(c.gpa, try c.gpa.dupeZ(u8, std.mem.trimEnd(u8, p.data[9..], "\n")));
    }
}

pub fn writer(c: *Ctx, path: Str, r: *Io.Reader) !void {
    var target = t.open(c, path) catch t.open(c, fmt(c, "{s}/.git", .{path})) catch c.die("'{s}' does not appear to be a git repository", .{path});
    defer target.deinit();
    try @import("export_archive.zig").generate(c, try arguments(c, r), target);
}

fn sendArgs(c: *Ctx, w: *Io.Writer, args: []const Str) !void {
    for (args) |arg| try pkt.write(w, fmt(c, "argument {s}\n", .{arg}));
    try pkt.control(w, .flush);
    try w.flush();
}

pub fn upload(c: *Ctx, path: Str, r: *Io.Reader) !void {
    const args = try arguments(c, r);
    var child = try std.process.spawn(c.io, .{
        .argv = &.{ try std.process.executablePathAlloc(c.io, c.gpa), "upload-archive--writer", path },
        .environ_map = c.env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(c.io);
    try c.out.writeAll("0008ACK\n0000");
    try c.out.flush();
    var buf: [8192]u8 = undefined;
    var request = child.stdin.?.writerStreaming(c.io, &buf);
    try sendArgs(c, &request.interface, args);
    child.stdin.?.close(c.io);
    child.stdin = null;
    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(std.heap.smp_allocator, c.io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    while (streams.fill(8192, .none)) |_| {
        for (0..2) |i| {
            const reader = streams.reader(i);
            while (reader.bufferedLen() != 0) {
                const data = reader.buffered()[0..@min(reader.bufferedLen(), pkt.max - 1)];
                try c.out.print("{x:0>4}{c}", .{ data.len + 5, @as(u8, @intCast(i + 1)) });
                try c.out.writeAll(data);
                reader.toss(data.len);
            }
        }
        try c.out.flush();
    } else |e| if (e != error.EndOfStream) return e;
    try streams.checkAnyError();
    const term = try child.wait(c.io);
    if (term != .exited or term.exited != 0) {
        try pkt.write(c.out, "\x03" ++ died);
        try c.out.flush();
        return error.ArchiverFailed;
    }
    try pkt.control(c.out, .flush);
    try c.out.flush();
}

pub fn client(c: *Ctx, args: []const [:0]const u8) !void {
    var remote: ?Str = null;
    var output: ?Str = null;
    var program: ?Str = null;
    var forward: std.ArrayList(Str) = .empty;
    var format = false;
    var flags = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--")) flags = false;
        const key = std.mem.sliceTo(arg, '=');
        if (flags and (eq(key, "--remote") or eq(key, "--exec") or eq(key, "--output") or eq(key, "-o"))) {
            const val = if (arg.len > key.len) arg[key.len + 1 ..] else blk: {
                i += 1;
                if (i == args.len) return error.Usage;
                break :blk args[i];
            };
            if (eq(key, "--remote")) remote = val else if (eq(key, "--exec")) program = val else output = val;
        } else {
            if (flags and eq(key, "--format")) format = true;
            try forward.append(c.gpa, arg);
        }
    }
    if (!format) if (output) |path| {
        for ([_]Str{ "zip", "tar.gz", "tgz" }) |kind| {
            if (std.mem.endsWith(u8, path, fmt(c, ".{s}", .{kind}))) try forward.insert(c.gpa, 0, fmt(c, "--format={s}", .{kind}));
        }
    };
    var fail: repo.OpenFailure = .{};
    var local = repo.open(c.io, c.gpa, c.env, &fail) catch null;
    defer if (local) |*l| l.deinit();
    const cfg = try @import("cmd_config.zig").read(c, if (local) |*l| l else null);
    const name = remote orelse return error.Usage;
    const url = cfg.get(fmt(c, "remote.{s}", .{name}), "url") orelse name;
    var ep = try net.Endpoint.parse(c, url);
    ep.check(c, &cfg);
    if (ep.helper_url == null and eq(ep.scheme, "file")) {
        ep.path = if (eq(ep.path, ".") and local != null) local.?.path else try @import("cmd_transport.zig").localPath(c, ep.path);
        if (eq(program orelse "", "git-upload-archive")) program = null;
    } else if (ep.helper_url == null and !eq(ep.scheme, "ssh") and !eq(ep.scheme, "git")) return error.UnsupportedTransport;
    var conn = try net.Connection.open(c, &cfg, ep, program, false, null, false, "upload-archive");
    defer conn.close();
    try sendArgs(c, conn.w, forward.items);
    try conn.closeInput();
    var buf: [pkt.max]u8 = undefined;
    const ack = try pkt.read(conn.r, &buf);
    if (ack != .data or !eq(std.mem.trimEnd(u8, ack.data, "\n"), "ACK") or try pkt.read(conn.r, &buf) != .flush) return error.BadAck;
    var lock: ?@import("index.zig").Lock = if (output) |path| try .acquire(c.io, fmt(c, "{s}.lock", .{path}), path) else null;
    defer if (lock) |*l| l.deinit(c.io);
    while (true) {
        const p = try pkt.read(conn.r, &buf);
        if (p == .flush) break;
        if (p != .data or p.data.len == 0) return error.BadPacket;
        const data = p.data[1..];
        switch (p.data[0]) {
            1 => if (lock) |*l| try l.file.writeStreamingAll(c.io, data) else try c.out.writeAll(data),
            2 => {
                var it = std.mem.tokenizeScalar(u8, data, '\n');
                while (it.next()) |line| try c.err.print("remote: {s}        \n", .{line});
            },
            3 => {
                try c.err.print("remote: {s}\n", .{data});
                return error.Rejected;
            },
            else => return error.BadPacket,
        }
    }
    try conn.finish();
    if (lock) |*l| try l.commit(c.io, "");
}
