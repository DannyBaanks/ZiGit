//! Git credential-cache protocol. Only a store starts the daemon. Each
//! credential owns its request arena so forgetting it releases the secret.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const t = @import("transport.zig");
const eq = t.eq;
const fmt = t.fmt;
const Str = []const u8;
const Ctx = @import("main.zig").Ctx;
const Credential = @import("net_credential.zig").Credential;
const Arena = std.heap.ArenaAllocator;
const Dir = Io.Dir;
const limit = 1024 * 1024;

fn defaultPath(c: *Ctx) !Str {
    const home = c.env.get("HOME");
    if (home) |h| {
        const old = fmt(c, "{s}/.git-credential-cache", .{h});
        if (Dir.cwd().statFile(c.io, old, .{})) |st| {
            if (st.kind == .directory) return fmt(c, "{s}/socket", .{old});
        } else |_| {}
    }
    const xdg = c.env.get("XDG_CACHE_HOME") orelse "";
    const root = if (xdg.len != 0) xdg else fmt(c, "{s}/.cache", .{home orelse return error.NoHome});
    return fmt(c, "{s}/git/credential/socket", .{root});
}

// Pin the private directory, including for paths longer than sun_path.
const Socket = struct {
    dir: Dir,
    name: Str,
    addr: Io.net.UnixAddress,
    fn open(c: *Ctx, path: Str, create: bool) !Socket {
        if (!std.fs.path.isAbsolute(path)) c.die("socket directory must be an absolute path", .{});
        const parent = std.fs.path.dirname(path) orelse return error.BadPath;
        const name = std.fs.path.basename(path);
        if (name.len == 0 or eq(name, ".") or eq(name, "..")) return error.BadPath;
        // An existing directory may be reached through a symlink (t0301.43);
        // createDirPath reports NotDir for that, so only create a missing one.
        const dir = Dir.cwd().openDir(c.io, parent, .{}) catch |e| switch (e) {
            error.FileNotFound => if (create) blk: {
                _ = try Dir.cwd().createDirPathStatus(c.io, parent, .fromMode(0o700));
                break :blk try Dir.cwd().openDir(c.io, parent, .{});
            } else return e,
            else => return e,
        };
        errdefer dir.close(c.io);
        var info: linux.Statx = undefined;
        if (linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &info) != 0 or !info.mask.UID or !info.mask.MODE or info.uid != linux.geteuid() or info.mode & 0o077 != 0) return error.InsecureSocketDirectory;
        return .{ .dir = dir, .name = name, .addr = try .init(fmt(c, "/proc/self/fd/{d}/{s}", .{ dir.handle, name })) };
    }
    fn unlink(self: Socket, c: *Ctx) void {
        self.dir.deleteFile(c.io, self.name) catch {};
    }
};

fn start(c: *Ctx, path: Str) !void {
    var child = try std.process.spawn(c.io, .{
        .argv = &.{ try std.process.executablePathAlloc(c.io, c.gpa), "credential-cache--daemon", path },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .environ_map = c.env,
    });
    errdefer child.kill(c.io);
    var buf: [16]u8 = undefined;
    var r = child.stdout.?.readerStreaming(c.io, &buf);
    if (!eq(try r.interface.take(3), "ok\n")) return error.DaemonFailed;
    child.stdout.?.close(c.io);
}

fn client(c: *Ctx, path: Str, action: Str, timeout: u32) !void {
    const store = eq(action, "store");
    if (!store and !eq(action, "get") and !eq(action, "erase") and !eq(action, "exit")) return;
    const socket = Socket.open(c, path, store) catch |e| if (!store and e == error.FileNotFound) return else return e;
    defer socket.dir.close(c.io);
    var buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(c.io, &buf);
    const data = if (eq(action, "exit")) "" else try input.interface.allocRemaining(c.gpa, .limited(limit));
    const conn = socket.addr.connect(c.io) catch |e| blk: {
        if (e != error.FileNotFound and e != error.Unexpected) return e;
        if (!store) return;
        // A competing client may have started the daemon in the meantime.
        start(c, path) catch {};
        break :blk try socket.addr.connect(c.io);
    };
    defer conn.close(c.io);
    const file: Io.File = .{ .handle = conn.socket.handle, .flags = .{ .nonblocking = false } };
    try file.writeStreamingAll(c.io, fmt(c, "action={s}\ntimeout={d}\n{s}", .{ action, timeout, data }));
    try conn.shutdown(c.io, .send);
    var reply = file.readerStreaming(c.io, &buf);
    try c.out.writeAll(try reply.interface.allocRemaining(c.gpa, .limited(limit)));
}

const Entry = struct { arena: Arena, cred: Credential, expires: i64 };
const Cache = struct {
    entries: std.ArrayList(Entry) = .empty,
    fn remove(self: *Cache, i: usize) void {
        const old = self.entries.orderedRemove(i);
        old.arena.deinit();
    }
    fn deinit(self: *Cache) void {
        for (self.entries.items) |entry| entry.arena.deinit();
        self.entries.deinit(std.heap.page_allocator);
    }
    fn expire(self: *Cache, now: i64) ?i64 {
        var next: ?i64 = null;
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            const end = self.entries.items[i].expires;
            if (end <= now) self.remove(i) else next = @min(next orelse end, end);
        }
        return next;
    }
    fn serve(self: *Cache, ctx: *Ctx, file: Io.File) !bool {
        var arena = Arena.init(std.heap.page_allocator);
        defer arena.deinit();
        var c = ctx.*;
        c.gpa = arena.allocator();
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(c.io, &buf);
        const data = try reader.interface.allocRemaining(c.gpa, .limited(limit + 128));
        return self.handle(&c, file, &arena, data);
    }
    fn handle(self: *Cache, context: *Ctx, file: Io.File, arena: *Arena, data: Str) !bool {
        var c = context.*;
        var buf: [8192]u8 = undefined;
        var lines = std.mem.splitScalar(u8, data, '\n');
        const first = lines.next() orelse return false;
        const second = lines.next() orelse return false;
        if (!t.starts(first, "action=") or !t.starts(second, "timeout=")) return false;
        const action = first[7..];
        if (eq(action, "exit")) return true;
        const seconds = try std.fmt.parseInt(u32, second[8..], 10);
        var cred: Credential = .{};
        try cred.parse(&c, lines.rest());
        const now = Io.Clock.awake.now(c.io).toSeconds();
        _ = self.expire(now);
        const store = eq(action, "store");
        if (store and (cred.username == null or cred.password == null)) return false;
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const other = self.entries.items[i].cred;
            if (cred.matches(other, false)) {
                if (eq(action, "get")) {
                    var w = file.writerStreaming(c.io, &buf);
                    const answer: Credential = .{ .username = other.username, .password = other.password, .oauth_refresh_token = other.oauth_refresh_token, .password_expiry_utc = other.password_expiry_utc };
                    try answer.write(&w.interface);
                    try w.interface.flush();
                    return false;
                }
                if (store or (eq(action, "erase") and (cred.password == null or eq(cred.password.?, other.password.?)))) {
                    self.remove(i);
                    continue;
                }
            }
            i += 1;
        }
        if (store and seconds > 0) {
            try self.entries.append(std.heap.page_allocator, .{ .arena = arena.*, .cred = cred, .expires = now + seconds });
            arena.* = Arena.init(std.heap.page_allocator);
        }
        return false;
    }
};

fn daemon(c: *Ctx, path: Str, debug: bool) !void {
    const socket = try Socket.open(c, path, true);
    defer socket.dir.close(c.io);
    var server = try socket.addr.listen(c.io, .{});
    defer server.deinit(c.io);
    var linked = true;
    defer if (linked) socket.unlink(c);
    try c.out.writeAll("ok\n");
    try c.out.flush();
    Io.File.stdout().close(c.io);
    if (!debug) Io.File.stderr().close(c.io);
    var cache: Cache = .{};
    defer cache.deinit();
    var idle = Io.Clock.awake.now(c.io).toSeconds() + 30;
    while (true) {
        const now = Io.Clock.awake.now(c.io).toSeconds();
        const until = cache.expire(now) orelse idle;
        if (until <= now) return;
        var poll = [_]linux.pollfd{.{ .fd = server.socket.handle, .events = linux.POLL.IN, .revents = 0 }};
        const n = linux.poll(&poll, 1, @intCast(@min(until - now, 86400) * 1000));
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.PollFailed,
        }
        if (n == 0) continue;
        const conn = try server.accept(c.io);
        defer conn.close(c.io);
        if (cache.serve(c, .{ .handle = conn.socket.handle, .flags = .{ .nonblocking = false } }) catch false) {
            socket.unlink(c);
            linked = false;
            return;
        }
        idle = Io.Clock.awake.now(c.io).toSeconds() + 30;
    }
}

pub fn run(c: *Ctx, is_daemon: bool, args: []const [:0]const u8) !void {
    var path: ?Str = null;
    var action: ?Str = null;
    var debug = false;
    var timeout: u32 = 900;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const key = std.mem.sliceTo(arg, '=');
        if (is_daemon and eq(arg, "--debug")) debug = true else if (!is_daemon and (eq(key, "--socket") or eq(key, "--timeout"))) {
            const val = if (key.len < arg.len) arg[key.len + 1 ..] else blk: {
                i += 1;
                if (i >= args.len) return error.Usage;
                break :blk args[i];
            };
            if (eq(key, "--socket")) path = val else timeout = try std.fmt.parseInt(u32, val, 10);
        } else if (!t.starts(arg, "-") and action == null) action = arg else return error.Usage;
    }
    const op = action orelse return error.Usage;
    if (is_daemon) return daemon(c, op, debug);
    try client(c, path orelse try defaultPath(c), op, timeout);
}

fn exchangeForTest(cache: *Cache, req: Str, expected: ?Str) !void {
    const io = std.testing.io;
    var c: Ctx = .{ .io = io, .env = undefined, .gpa = std.testing.allocator, .out = undefined, .err = undefined };
    var fds: [2]i32 = undefined;
    try std.testing.expect(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &fds) == 0);
    const peer: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const server: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    var arena = Arena.init(std.heap.page_allocator);
    defer arena.deinit();
    c.gpa = arena.allocator();
    if (expected) |answer| {
        defer peer.close(io);
        {
            defer server.close(io);
            try std.testing.expectEqual(t.starts(req, "action=exit"), try cache.handle(&c, server, &arena, req));
        }
        var buf: [1024]u8 = undefined;
        var input = peer.readerStreaming(io, &buf);
        const result = try input.interface.allocRemaining(std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(result);
        try std.testing.expectEqualStrings(answer, result);
    } else {
        defer server.close(io);
        peer.close(io);
        try std.testing.expectError(error.WriteFailed, cache.handle(&c, server, &arena, req));
    }
}

test "cache keeps credentials after socket write failure, erases selectively and expires" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var cache: Cache = .{};
    defer cache.deinit();
    const key = "timeout=900\nprotocol=https\nhost=example.org\n";
    const fields = "username=u\npassword=secret\noauth_refresh_token=r\npassword_expiry_utc=9999999999\n";
    try exchangeForTest(&cache, "action=store\n" ++ key ++ fields, "");
    try exchangeForTest(&cache, "action=get\n" ++ key, null);
    try exchangeForTest(&cache, "action=erase\n" ++ key ++ "password=other\n", "");
    try exchangeForTest(&cache, "action=get\n" ++ key, fields);
    try exchangeForTest(&cache, "action=erase\n" ++ key, "");
    try exchangeForTest(&cache, "action=get\n" ++ key, "");
    try exchangeForTest(&cache, "action=store\n" ++ key ++ fields, "");
    try std.testing.expect(cache.expire(std.math.maxInt(i64)) == null);
    try exchangeForTest(&cache, "action=get\n" ++ key, "");
    try exchangeForTest(&cache, "action=exit\n" ++ key, "");
}
