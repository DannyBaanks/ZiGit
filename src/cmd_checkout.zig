const std = @import("std");
const main = @import("main.zig");
const ci = @import("cmd_index.zig");
const index = @import("index.zig");
const refs = @import("refs.zig");
const branch = @import("checkout_branch.zig");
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
    if (eq(cmd, "branch")) return branch.run(s, args);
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
    if (eq(cmd, "checkout-index")) try checkoutIndex(s, args) else try readTree(s, args, bytes == null);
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

const Index = index.Index;
const Oid = @import("object.zig").Oid;
const Paths = std.ArrayList(Str);

pub fn mergeArgs(args: Args) bool {
    for (args) |arg| if (eq(arg, "--reset") or (starts(arg, "-") and !starts(arg, "--") and std.mem.indexOfAny(u8, arg, "mui") != null)) return true;
    return false;
}
fn tree(s: *State, name: Str) !Index {
    var tmp = s.*;
    tmp.idx = .{};
    const id = refs.resolve(s.repo, name, null) catch return s.fatal("Not a valid object name {s}", .{name});
    try ci.unpack(&tmp, try ci.treeObject(s.repo, id), "", 0);
    return tmp.idx;
}
fn same(x: ?*Entry, y: ?*Entry) bool {
    if (x == null or y == null) return x == y;
    return x.?.oid.eql(y.?.oid) and x.?.stat.mode == y.?.stat.mode and x.?.stage == y.?.stage;
}
fn less(_: void, x: Str, y: Str) bool {
    return std.mem.lessThan(u8, x, y);
}
fn unionPaths(s: *State, sets: []const Index) ![]Str {
    var map: std.StringHashMapUnmanaged(void) = .empty;
    var paths: Paths = .empty;
    for (sets) |set| for (set.entries.items) |e| {
        if (!(try map.getOrPut(s.ctx.gpa, e.path)).found_existing) try paths.append(s.ctx.gpa, e.path);
    };
    std.mem.sort(Str, paths.items, {}, less);
    return paths.items;
}

fn removeFile(s: *State, path: Str) !void {
    const st = s.stat(path, null) catch |e| switch (e) {
        error.BeyondLink => return,
        else => return e,
    };
    if (st == null or st.?.mode == 0o040000) return;
    const abs = try s.workPath(path);
    try Dir.cwd().deleteFile(s.ctx.io, abs);
    var dir = std.fs.path.dirname(abs);
    while (dir) |d| : (dir = std.fs.path.dirname(d)) {
        if (d.len <= s.root.len) break;
        Dir.cwd().deleteDir(s.ctx.io, d) catch break;
    }
}

const Plan = struct {
    result: Index,
    remove: Paths = .empty,
    write: Paths = .empty,

    fn set(p: *Plan, s: *State, path: Str, next: ?*Entry, work: bool) !void {
        const a = s.ctx.gpa;
        if (next) |e| {
            try p.result.put(a, e.*);
            if (work) try p.write.append(a, path);
        } else {
            _ = p.result.remove(path);
            if (work) try p.remove.append(a, path);
        }
    }
    fn apply(p: *Plan, s: *State, stage: bool) !void {
        for (p.remove.items) |path| try removeFile(s, path);
        for (p.write.items) |path| {
            const e = p.result.find(path).?;
            const dest = try s.workPath(path);
            if (try s.stat(path, e)) |st| {
                if (st.mode == 0o040000) try Dir.cwd().deleteDir(s.ctx.io, dest);
            }
            try materialize(s, e.*, dest, true);
            if (stage) try refresh(s, e) else if (s.idx.find(path)) |old| {
                if (same(old, e)) try refresh(s, old);
            }
        }
        if (stage) s.idx = p.result;
        s.dirty = true;
    }
};

const Merge = struct { work: bool = false, reset: bool = false, ignore: bool = false, porcelain: bool = false, initial: bool = false };
fn readTree(s: *State, args: Args, initial: bool) !void {
    var opts = Merge{ .initial = initial };
    var m = false;
    var names: Paths = .empty;
    for (args) |arg| {
        if (eq(arg, "--reset")) opts.reset = true else if (starts(arg, "-")) {
            for (arg[1..]) |c| switch (c) {
                'm' => m = true,
                'u' => opts.work = true,
                'i' => opts.ignore = true,
                else => return s.usage("read-tree"),
            };
        } else try names.append(s.ctx.gpa, arg);
    }
    if (opts.work and opts.ignore) return s.fatal("-u and -i at the same time makes no sense", .{});
    if (!m and !opts.reset) return s.fatal("-{s} is meaningless without -m, --reset, or --prefix", .{if (opts.work) "u" else "i"});
    if (names.items.len < 1 or names.items.len > 2 or (opts.reset and m)) return s.usage("read-tree");
    const base = if (names.items.len == 2) try tree(s, names.items[0]) else null;
    try merge(s, base, try tree(s, names.getLast()), opts);
}

fn conflicts(s: *State, paths: Paths, untracked: bool) !void {
    if (paths.items.len == 0) return;
    const w = s.ctx.err;
    try w.print("error: {s} would be overwritten by checkout:\n", .{if (untracked) "The following untracked working tree files" else "Your local changes to the following files"});
    for (paths.items) |path| try w.print("\t{s}\n", .{path});
    try w.print("Please {s} before you switch branches.\n", .{if (untracked) "move or remove them" else "commit your changes or stash them"});
}

// Validate the entire transition before touching the worktree. Unchanged
// tree entries carry staged changes, including staged deletions.
fn merge(s: *State, base: ?Index, target: Index, opt: Merge) !void {
    const a = s.ctx.gpa;
    var plan = Plan{ .result = .{ .version = s.idx.version } };
    var dirty: Paths = .empty;
    var unknown: Paths = .empty;
    const old = base orelse Index{};
    for (try unionPaths(s, &.{ s.idx, old, target })) |path| {
        const i = s.idx.find(path);
        const h = old.find(path);
        const n = target.find(path);
        if (i != null and i.?.stage != 0 and !opt.reset) return s.fatal("You need to resolve your current index first", .{});
        if (!opt.reset and (same(i, n) or (base != null and same(h, n) and !opt.initial))) {
            if (i) |e| try plan.result.put(a, e.*);
            continue;
        }
        const staged = base != null and !same(i, h) and !opt.initial;
        var modified = false;
        if (!opt.reset and !opt.ignore and !staged) {
            if (i) |e| {
                if (try s.stat(path, e)) |st| modified = try s.changed(e.*, st);
            } else if (opt.work and n != null) {
                const st = s.stat(path, null) catch |err| switch (err) {
                    error.BeyondLink => null,
                    else => return err,
                };
                if (st != null and st.?.mode != 0o040000) {
                    if (opt.porcelain) try unknown.append(a, path) else {
                        try s.ctx.err.print("error: Untracked working tree file '{s}' would be overwritten by merge.\n", .{path});
                        return error.Reported;
                    }
                }
            }
        }
        if (!opt.reset and (staged or modified)) {
            if (opt.porcelain) try dirty.append(a, path) else {
                try s.ctx.err.print("error: Entry '{s}' {s}. Cannot merge.\n", .{ path, if (staged) "would be overwritten by merge" else "not uptodate" });
                return error.Reported;
            }
        }
        try plan.set(s, path, n, opt.work and (i != null or n != null));
    }
    if (dirty.items.len + unknown.items.len != 0) {
        try conflicts(s, dirty, false);
        try conflicts(s, unknown, true);
        try s.ctx.err.writeAll("Aborting\n");
        return error.Refused;
    }
    try plan.apply(s, true);
}
