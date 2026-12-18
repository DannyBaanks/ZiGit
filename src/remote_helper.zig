//! Standalone entry point for git-remote-*, git-pickaxe and git-subtree.
//! See remote_helper_build.zig for installation.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Ctx = @import("main.zig").Ctx;
const Args = []const [:0]const u8;
const Str = []const u8;
const t = @import("transport.zig");
const eq = t.eq;

pub const std_options = @import("main.zig").std_options;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var stdout: [8192]u8 = undefined;
    var stderr: [1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(init.io, &stdout);
    var err = Io.File.stderr().writerStreaming(init.io, &stderr);
    var c: Ctx = .{ .io = init.io, .gpa = a, .env = init.environ_map, .out = &out.interface, .err = &err.interface };
    const argv = try init.minimal.args.toSlice(a);
    const base = std.fs.path.basename(argv[0]);
    var front = @import("cmd_cli.zig").Front{ .ctx = &c, .env = init.environ_map };
    const words = if (t.starts(base, "git-")) try mem.concat(a, [:0]const u8, &.{ &.{try a.dupeZ(u8, base[4..])}, argv[1..] }) else argv[1..];
    const cmd = try front.parse(words);
    // Local subtree operations re-exec this binary as the pack server.
    if (eq(cmd[0], "receive-pack") or eq(cmd[0], "upload-pack")) {
        @import("cmd_transport.zig").run(&c, cmd[0], cmd[1..]);
        c.exit(0);
    }
    if (!handles(cmd[0])) c.die("unknown helper '{s}'", .{cmd[0]});
    run(&c, cmd[0], cmd[1..]);
}

pub const names = [_]Str{ "remote-ext", "remote-fd", "remote-http", "remote-https", "remote-ftp", "remote-ftps", "pickaxe", "subtree" };

pub fn handles(cmd: Str) bool {
    for (names) |name| {
        if (eq(name, cmd)) return true;
    }
    return false;
}

pub fn run(c: *Ctx, cmd: Str, args: Args) noreturn {
    if (eq(cmd, "pickaxe")) {
        @import("cmd_hist2.zig").run(c, "blame", args);
    } else if (eq(cmd, "subtree")) {
        @import("remote_helper_subtree.zig").run(c, args) catch |e| c.die("subtree: {t}", .{e});
    } else {
        var buf: [65536]u8 = undefined;
        var in = Io.File.stdin().readerStreaming(c.io, &buf);
        if (eq(cmd, "remote-ext") or eq(cmd, "remote-fd")) {
            connect(c, cmd, args, &in.interface) catch |e| c.die("{s}: {t}", .{ cmd, e });
        } else {
            @import("remote_helper_http.zig").run(c, args, &in.interface) catch |e| c.die("{s}: {t}", .{ cmd, e });
        }
    }
    c.exit(0);
}

fn descriptor(c: *Ctx, value: Str) i32 {
    const n = std.fmt.parseInt(i32, value, 10) catch c.die("Bad URL syntax", .{});
    if (mem.indexOfScalar(u8, value, '_') != null) c.die("Bad URL syntax", .{});
    return n;
}

fn connect(c: *Ctx, cmd: Str, args: Args, input: *Io.Reader) !void {
    const fd = eq(cmd, "remote-fd");
    if (args.len != 2) c.usage(if (fd) "git remote-fd <remote> <url>" else "git remote-ext <remote> <url>");
    const url = args[1];
    var output_fd: i32 = -1;
    if (fd) {
        var nums = mem.splitScalar(u8, mem.sliceTo(url, '/'), ',');
        const read_fd = descriptor(c, nums.next().?);
        output_fd = if (nums.next()) |s| descriptor(c, s) else read_fd;
        if (nums.next() != null) c.die("Bad URL syntax", .{});
    }
    while (try input.takeDelimiter('\n')) |raw| {
        const line = mem.trimEnd(u8, raw, " \t\r");
        if (eq(line, "capabilities")) {
            try c.out.writeAll("*connect\n\n");
            try c.out.flush();
        } else if (t.starts(line, "connect ")) {
            try c.out.writeByte('\n');
            try c.out.flush();
            const full = line["connect ".len..];
            const service = if (t.starts(full, "git-")) full[4..] else full;
            var env = try c.env.clone(c.gpa);
            const ep = try @import("wire_helper.zig").endpoint(cmd[7..], url, url);
            if (!fd) try validateExt(c, url);
            var conn = @import("wire_helper.zig").open(c, ep, service, &env) catch |e| {
                if (fd) return e;
                if (e == error.FileNotFound) try c.err.print("error: cannot run {s}: No such file or directory\n", .{mem.sliceTo(url, ' ')});
                c.die("Can't run specified command", .{});
            };
            defer conn.close();
            // Forward the buffered suffix too. A peer can send its first packet
            // before the helper has finished reading the connect line.
            var sender = try c.io.concurrent(forward, .{ input, &conn, output_fd });
            errdefer _ = sender.cancel(c.io);
            try pump(conn.r, c.out);
            const ok = sender.await(c.io);
            if (!ok) c.exit(1);
            if (!fd) {
                const term = try conn.child.wait(c.io);
                if (term != .exited or term.exited != 0) c.exit(1);
            }
            return;
        } else {
            if (fd) c.die("Bad command: {s}", .{line});
            try c.err.writeAll("Bad command");
            c.exit(1);
        }
    }
}

fn validateExt(c: *Ctx, url: Str) !void {
    var i: usize = 0;
    var start = true;
    while (i < url.len) : (i += 1) {
        if (url[i] == '%') {
            i += 1;
            if (i == url.len) c.die("remote-ext command has incomplete placeholder", .{});
            if (mem.indexOfScalar(u8, "sS% ", url[i]) == null and !(start and (url[i] == 'G' or url[i] == 'V')))
                c.die("Bad remote-ext placeholder '%{c}'.", .{url[i]});
            start = false;
        } else start = url[i] == ' ';
    }
}

fn pump(r: *Io.Reader, w: *Io.Writer) !void {
    while (r.stream(w, .unlimited)) |_| {
        try w.flush();
    } else |e| if (e != error.EndOfStream) return e;
}

fn forward(input: *Io.Reader, conn: *@import("net.zig").Connection, fd: i32) bool {
    const ok = if (pump(input, conn.w)) true else |_| false;
    if (!conn.borrowed) {
        conn.closeInput() catch return false;
    } else if (@import("builtin").os.tag != .windows) {
        // Sockets need a half-close. A pipe has a separate write end.
        if (std.posix.system.shutdown(fd, std.posix.SHUT.WR) != 0) {
            (Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(conn.c.io);
        }
    }
    return ok;
}
