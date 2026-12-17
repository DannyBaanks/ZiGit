const std = @import("std");
const main = @import("main.zig");
const ci = @import("cmd_index.zig");
const index = @import("index.zig");
const refs = @import("refs.zig");
const State = ci.State;
const Entry = index.Entry;
const Str = []const u8;
const Args = []const [:0]const u8;
const Dir = std.Io.Dir;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}

pub fn run(ctx: *main.Ctx, cmd: Str, args: Args) void {
    if (args.len == 1 and eq(args[0], "-h")) ctx.usage("git checkout [<options>]");
    var repo = ctx.openRepo();
    const cwd = std.process.currentPathAlloc(ctx.io, ctx.gpa) catch ctx.die("cannot get cwd", .{});
    var s = ci.initState(ctx, &repo, cwd) catch |e| ctx.die("{t}", .{e});
    execute(&s, cmd, args, cwd) catch |e| switch (e) {
        error.Reported => ctx.exit(128),
        error.Usage => ctx.exit(129),
        error.Refused => ctx.exit(1),
        else => ctx.die("{s}: {t}", .{ cmd, e }),
    };
    ctx.exit(s.code);
}

fn execute(s: *State, cmd: Str, args: Args, cwd: Str) anyerror!void {
    const ctx = s.ctx;
    const a = ctx.gpa;
    const path = if (ctx.env.get("GIT_INDEX_FILE")) |p| try std.fs.path.resolve(a, &.{ cwd, p }) else try std.fs.path.join(a, &.{ s.repo.path, "index" });
    const lock_path = try std.mem.concat(a, u8, &.{ path, ".lock" });
    const writing = !eq(cmd, "checkout-index") or for (args) |arg| {
        if (eq(arg, "--index") or (starts(arg, "-") and !starts(arg, "--") and std.mem.indexOfScalar(u8, arg, 'u') != null)) break true;
    } else false;
    var lock: ?index.Lock = if (writing) index.Lock.acquire(ctx.io, lock_path, path) catch return ci.lockFailed(s, lock_path) else null;
    defer if (lock) |*l| l.deinit(ctx.io);
    const bytes = Dir.cwd().readFileAlloc(ctx.io, path, a, .unlimited) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
    if (bytes) |data| s.idx = try index.Index.decode(a, s.repo.algo, data, ctx.err);
    try checkoutIndex(s, args);
    if (s.dirty) {
        if (s.idx.version == 0) s.idx.version = try s.initialVersion();
        try lock.?.commit(ctx.io, try s.idx.encode(a, s.repo.algo));
    }
}

fn checkoutIndex(s: *State, args: Args) !void {
    var all = false;
    var quiet = false;
    var force = false;
    var update = false;
    var stdin = false;
    var nul = false;
    var prefix: Str = "";
    var names: std.ArrayList(Str) = .empty;
    const a = s.ctx.gpa;
    var options = true;
    for (args) |arg| {
        if (!options or !starts(arg, "-")) {
            try names.append(a, arg);
            continue;
        }
        if (eq(arg, "--")) {
            options = false;
            continue;
        }
        if (starts(arg, "--prefix=")) {
            prefix = arg[9..];
            continue;
        }
        if (eq(arg, "--stdin")) {
            stdin = true;
            continue;
        }
        const flags: Str = if (eq(arg, "--all")) "a" else if (eq(arg, "--quiet")) "q" else if (eq(arg, "--force")) "f" else if (eq(arg, "--index")) "u" else arg[1..];
        for (flags) |c| switch (c) {
            'a' => all = true,
            'f' => force = true,
            'u' => update = true,
            'q' => quiet = true,
            'z' => nul = true,
            else => return s.usage("checkout-index"),
        };
    }
    if (stdin or all) {
        if (names.items.len != 0 or (stdin and all)) return s.usage("checkout-index");
    }
    if (stdin) {
        var it = std.mem.splitScalar(u8, s.ctx.readStdin(), if (nul) 0 else '\n');
        while (it.next()) |line| if (line.len != 0) {
            try names.append(a, if (!nul and line[0] == '"') try ci.unquote(a, line) else line);
        };
    }
    if (all) {
        for (s.idx.entries.items) |*e| if (starts(e.path, s.prefix) and e.flags & index.skip == 0 and e.stage == 0) {
            try exportEntry(s, e, prefix, force, quiet, update);
        };
    } else for (names.items) |name| {
        const e = s.idx.find(try s.normalize(name));
        if (e == null or e.?.stage != 0) {
            if (!quiet) try s.ctx.err.print("git checkout-index: {s} {s}\n", .{ name, if (e == null) "is not in the cache" else "is unmerged" });
            s.code = 1;
            continue;
        }
        try exportEntry(s, e.?, prefix, force, quiet, update);
    }
}

fn exportEntry(s: *State, e: *Entry, prefix: Str, force: bool, quiet: bool, update: bool) !void {
    const dest = if (prefix.len == 0) try s.workPath(e.path) else try std.fs.path.resolve(s.ctx.gpa, &.{ s.root, try std.mem.concat(s.ctx.gpa, u8, &.{ prefix, e.path }) });
    if (prefix.len == 0) {
        if (try s.stat(e.path, e)) |st| {
            if (std.meta.eql(st, e.stat)) return;
        }
    }
    if (!force) {
        if (Dir.cwd().statFile(s.ctx.io, dest, .{ .follow_symlinks = false })) |_| {
            if (!quiet) try s.ctx.err.print("{s}{s} already exists, no checkout\n", .{ prefix, e.path });
            s.code = 1;
            return;
        } else |err| if (err != error.FileNotFound) return err;
    }
    try materialize(s, e.*, dest, force);
    if (update and prefix.len == 0) {
        try refresh(s, e);
        s.dirty = true;
    }
}

fn refresh(s: *State, e: *Entry) !void {
    const mode = e.stat.mode;
    e.stat = (try s.stat(e.path, e)) orelse return error.MissingFile;
    e.stat.mode = mode;
}

// Check each leading component before creating children. Never follow a
// worktree symlink to place a file outside the selected directory.
fn materialize(s: *State, e: Entry, dest: Str, force: bool) !void {
    const io = s.ctx.io;
    const dir = Dir.cwd();
    const blob = try s.repo.readObject(&e.oid);
    if (blob.kind != .blob) return error.NotBlob;
    for (dest, 0..) |ch, i| {
        if (ch != '/' or i == 0) continue;
        const parent = dest[0..i];
        const st = dir.statFile(io, parent, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                try dir.createDir(io, parent, .default_dir);
                continue;
            },
            else => return err,
        };
        if (st.kind != .directory) return error.NotDir;
    }
    if (e.stat.mode == 0o120000 and refs.boolean(s.cfg.get("core", "symlinks"), true)) {
        if (std.mem.indexOfScalar(u8, blob.data, 0) != null) return error.InvalidLink;
        if (force) try dir.symLinkAtomic(io, blob.data, dest, .{}) else try dir.symLink(io, blob.data, dest, .{});
    } else {
        var tmp = try dir.createFileAtomic(io, dest, .{ .replace = force, .permissions = .fromMode(if (e.stat.mode == 0o100755) 0o777 else 0o666) });
        defer tmp.deinit(io);
        try tmp.file.writeStreamingAll(io, blob.data);
        if (force) try tmp.replace(io) else try tmp.link(io);
    }
}
