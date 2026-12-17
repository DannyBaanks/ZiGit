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

pub fn execute(s: *State, cmd: Str, args: Args, cwd: Str) anyerror!void {
    s.cfg = try @import("cmd_config.zig").read(s.ctx, s.repo);
    if (eq(cmd, "branch")) return branch.run(s, args);
    if (s.repo.common == null and refs.boolean(s.cfg.get("core", "bare"), false) and !eq(cmd, "read-tree") and s.ctx.env.get("GIT_WORK_TREE") == null) return s.fatal("this operation must be run in a work tree", .{});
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
    var action: ?Action = null;
    if (eq(cmd, "checkout-index")) try checkoutIndex(s, args) else if (eq(cmd, "read-tree")) try readTree(s, args, bytes == null) else action = try runPorcelain(s, cmd, args);
    if (s.dirty) {
        if (s.idx.version == 0) s.idx.version = try s.initialVersion();
        try lock.?.commit(ctx.io, try s.idx.encode(a, s.repo.algo));
    }
    if (action) |pending| {
        try pending.finish(s);
        if (!pending.reset) try @import("sign_hooks.zig").checkout(s, pending.before, pending.id, true);
    } else if (eq(cmd, "checkout") and try @import("sign_hooks.zig").exists(s, "post-checkout")) {
        var store = refs.Store{ .repo = s.repo };
        const id = (try store.follow("HEAD")).value.oid orelse Oid{ .algo = s.repo.algo };
        try @import("sign_hooks.zig").checkout(s, id, id, false);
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
    var pos: usize = 0;
    while (pos < args.len) : (pos += 1) {
        const arg = args[pos];
        if (!options or !starts(arg, "-")) {
            try names.append(a, arg);
            continue;
        }
        if (eq(arg, "--")) {
            options = false;
            continue;
        }
        if (eq(arg, "--prefix")) {
            pos += 1;
            if (pos >= args.len) return s.usage("checkout-index");
            prefix = args[pos];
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
        const info = s.stat(e.path, e) catch |err| switch (err) {
            error.BeyondLink => null,
            else => return err,
        };
        if (info) |st| {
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
    try materialize(s, e.*, dest, force, force and prefix.len == 0);
    if (update and prefix.len == 0) {
        try refresh(s, e);
        s.dirty = true;
    }
}

pub fn refresh(s: *State, e: *Entry) !void {
    const mode = e.stat.mode;
    e.stat = (try s.stat(e.path, e)) orelse return error.MissingFile;
    e.stat.mode = mode;
}

// Check each leading component before creating children. Never follow a
// worktree symlink to place a file outside the selected directory.
pub fn materialize(s: *State, e: Entry, dest: Str, force: bool, clear: bool) !void {
    const io = s.ctx.io;
    const dir = Dir.cwd();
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
        if (st.kind != .directory) {
            if (!clear or i <= s.root.len or !starts(parent, s.root)) return error.NotDir;
            try dir.deleteFile(io, parent);
            try dir.createDir(io, parent, .default_dir);
        }
    }
    if (e.stat.mode == 0o160000) {
        if (dir.statFile(io, dest, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .directory) return;
            if (!force) return error.PathAlreadyExists;
            try dir.deleteFile(io, dest);
        } else |err| if (err != error.FileNotFound) return err;
        return dir.createDir(io, dest, .default_dir);
    }
    var reader = s.repo.*;
    reader.gpa = std.heap.smp_allocator;
    const blob = try reader.readObject(&e.oid);
    defer blob.deinit(reader.gpa);
    if (blob.kind != .blob) return error.NotBlob;
    const data = try @import("convert.zig").smudge(s, e, blob.data);
    if (clear) {
        if (dir.statFile(io, dest, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .directory) try dir.deleteTree(io, dest);
        } else |err| if (err != error.FileNotFound) return err;
    }
    if (e.stat.mode == 0o120000 and refs.boolean(s.cfg.get("core", "symlinks"), true)) {
        if (std.mem.indexOfScalar(u8, blob.data, 0) != null) return error.InvalidLink;
        if (force) try dir.symLinkAtomic(io, blob.data, dest, .{}) else try dir.symLink(io, blob.data, dest, .{});
    } else {
        var tmp = try dir.createFileAtomic(io, dest, .{ .replace = force, .permissions = if (e.stat.mode == 0o100755) .executable_file else .default_file });
        defer tmp.deinit(io);
        try tmp.file.writeStreamingAll(io, data);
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
pub fn tree(s: *State, name: Str) !Index {
    var tmp = s.*;
    tmp.idx = .{};
    const id = refs.resolve(s.repo, name, null) catch return s.fatal("Not a valid object name {s}", .{name});
    try ci.unpack(&tmp, try ci.treeObject(s.repo, id), "", 0);
    return tmp.idx;
}
pub fn same(x: ?*Entry, y: ?*Entry) bool {
    if (x == null or y == null) return x == y;
    return x.?.oid.eql(y.?.oid) and x.?.stat.mode == y.?.stat.mode and x.?.stage == y.?.stage;
}
fn less(_: void, x: Str, y: Str) bool {
    return std.mem.lessThan(u8, x, y);
}
pub fn unionPaths(s: *State, sets: []const Index) ![]Str {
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
    clear: bool = false,
    transition: bool = false,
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
        // A full transition uses the destination index, with a worktree
        // fallback only after obsolete attributes have been removed.
        if (p.transition and p.write.items.len != 0) {
            s.idx = p.result;
            s.attrs = try @import("attr.zig").Store.init(s, .checkout, null);
        }
        for (p.write.items) |path| {
            const e = p.result.find(path).?;
            const dest = try s.workPath(path);
            if (!p.clear and e.stat.mode != 0o160000) if (try s.stat(path, e)) |st| {
                if (st.mode == 0o040000) try Dir.cwd().deleteDir(s.ctx.io, dest);
            };
            try materialize(s, e.*, dest, true, p.clear);
            if (stage) try refresh(s, e) else if (s.idx.find(path)) |old| {
                if (same(old, e)) try refresh(s, old);
            }
        }
        if (stage) s.idx = p.result;
        s.dirty = true;
    }
};

const Merge = struct { recurse: bool = false, work: bool = false, reset: bool = false, ignore: bool = false, porcelain: bool = false, initial: bool = false };
fn readTree(s: *State, args: Args, initial: bool) !void {
    var opts = Merge{ .initial = initial };
    var m = false;
    var names: Paths = .empty;
    for (args) |arg| {
        if (eq(arg, "--recurse-submodules") or eq(arg, "--no-recurse-submodules")) {
            opts.recurse = eq(arg, "--recurse-submodules");
        } else if (eq(arg, "--reset")) opts.reset = true else if (starts(arg, "-")) {
            for (arg[1..]) |c| switch (c) {
                'm' => m = true,
                'u' => opts.work = true,
                'i' => opts.ignore = true,
                else => return s.usage("read-tree"),
            };
        } else try names.append(s.ctx.gpa, arg);
    }
    if (opts.work and refs.boolean(s.cfg.get("core", "bare"), false) and s.ctx.env.get("GIT_WORK_TREE") == null) return s.fatal("this operation must be run in a work tree", .{});
    if (opts.work and opts.ignore) return s.fatal("-u and -i at the same time makes no sense", .{});
    if (!m and !opts.reset) return s.fatal("-{s} is meaningless without -m, --reset, or --prefix", .{if (opts.work) "u" else "i"});
    if (names.items.len < 1 or names.items.len > 2 or (opts.reset and m)) return s.usage("read-tree");
    const base = if (names.items.len == 2) try tree(s, names.items[0]) else null;
    try merge(s, base, try tree(s, names.getLast()), opts);
}

// A directory can replace a file only if every child is accounted for.
// Inspect directories without following symbolic links, including .git.
fn untrackedIn(s: *State, path: Str) anyerror!bool {
    var d = try Dir.cwd().openDir(s.ctx.io, try s.workPath(path), .{ .iterate = true, .follow_symlinks = false });
    defer d.close(s.ctx.io);
    var it = d.iterate();
    while (try it.next(s.ctx.io)) |entry| {
        const sub = branch.fmt(s, "{s}/{s}", .{ path, entry.name });
        if (entry.kind == .directory) {
            if (try untrackedIn(s, sub)) return true;
        } else if (s.idx.find(sub) == null) return true;
    }
    return false;
}

const Obstructions = struct {
    overwritten: Paths = .empty,
    removed: Paths = .empty,
    dirs: Paths = .empty,

    fn check(b: *Obstructions, s: *State, path: Str, remove: bool, porcelain: bool) !void {
        for (path, 0..) |ch, i| {
            if (ch != '/') continue;
            const part = path[0..i];
            const st = try s.stat(part, null) orelse return;
            if (st.mode != 0o040000) {
                if (!remove and s.idx.find(part) == null) try b.block(s, part, false, porcelain);
                return;
            }
        }
        const st = try s.stat(path, null) orelse return;
        if (st.mode != 0o040000) return b.block(s, path, remove, porcelain);
        if (!remove and try untrackedIn(s, path)) {
            if (!porcelain) {
                try s.ctx.err.print("error: Updating '{s}' would lose untracked files in it\n", .{path});
                return error.Reported;
            }
            try b.dirs.append(s.ctx.gpa, path);
        }
    }

    fn block(b: *Obstructions, s: *State, path: Str, remove: bool, porcelain: bool) !void {
        if (!porcelain) {
            try s.ctx.err.print("error: Untracked working tree file '{s}' would be {s} by merge.\n", .{ path, if (remove) "removed" else "overwritten" });
            return error.Reported;
        }
        const list = if (remove) &b.removed else &b.overwritten;
        if (list.items.len == 0 or !eq(list.getLast(), path)) try list.append(s.ctx.gpa, path);
    }

    fn reject(b: Obstructions, s: *State, dirty: Paths) !void {
        if (dirty.items.len + b.overwritten.items.len + b.removed.items.len + b.dirs.items.len == 0) return;
        const w = s.ctx.err;
        if (b.dirs.items.len != 0) {
            try w.writeAll("error: Updating the following directories would lose untracked files in them:\n");
            for (b.dirs.items) |p| try w.print("\t{s}\n", .{p});
            try w.writeByte('\n');
        }
        try conflicts(s, dirty, false, false);
        try conflicts(s, b.overwritten, true, false);
        try conflicts(s, b.removed, true, true);
        try w.writeAll("Aborting\n");
        return error.Refused;
    }
};

fn conflicts(s: *State, paths: Paths, untracked: bool, remove: bool) !void {
    if (paths.items.len == 0) return;
    const w = s.ctx.err;
    try w.print("error: {s} would be {s} by checkout:\n", .{ if (untracked) "The following untracked working tree files" else "Your local changes to the following files", if (remove) "removed" else "overwritten" });
    for (paths.items) |path| try w.print("\t{s}\n", .{path});
    try w.print("Please {s} before you switch branches.\n", .{if (untracked) "move or remove them" else "commit your changes or stash them"});
}

// Validate the entire transition before touching the worktree. Unchanged
// tree entries carry staged changes, including staged deletions.
fn merge(s: *State, base: ?Index, target: Index, opt: Merge) !void {
    const a = s.ctx.gpa;
    var plan = Plan{ .transition = true, .clear = opt.reset, .result = .{ .version = s.idx.version } };
    var dirty: Paths = .empty;
    var blockers = Obstructions{};
    const old = base orelse Index{};
    for (try unionPaths(s, &.{ s.idx, old, target })) |path| {
        const i = s.idx.find(path);
        const h = old.find(path);
        const n = target.find(path);
        if (i != null and i.?.stage != 0 and !opt.reset) return s.fatal("You need to resolve your current index first", .{});
        if (!opt.reset and opt.work and i == null and h != null and n == null) try blockers.check(s, path, true, opt.porcelain);
        if (!opt.reset and (same(i, n) or (base != null and same(h, n) and !opt.initial))) {
            if (i) |e| try plan.result.put(a, e.*);
            continue;
        }
        if (opt.reset and !opt.work and same(i, n) and i != null) {
            try plan.result.put(a, i.?.*);
            continue;
        }
        const staged = base != null and !same(i, h) and !opt.initial;
        var modified = false;
        if (!opt.reset and !opt.ignore and !staged) {
            if (i) |e| {
                if (try s.stat(path, e)) |st| modified = try s.changed(e.*, st);
            } else if (opt.work and n != null and n.?.stat.mode != 0o160000) try blockers.check(s, path, false, opt.porcelain);
        }
        if (!opt.reset and (staged or modified)) {
            if (opt.porcelain) try dirty.append(a, path) else {
                try s.ctx.err.print("error: Entry '{s}' {s}. Cannot merge.\n", .{ path, if (staged) "would be overwritten by merge" else "not uptodate" });
                return error.Reported;
            }
        }
        if (opt.reset and !opt.work and i != null and n != null) n.?.flags |= i.?.flags & index.skip;
        try plan.set(s, path, n, opt.work and (i != null or n != null));
    }
    try blockers.reject(s, dirty);
    if (opt.work and opt.recurse) try @import("sub_recurse.zig").checkout(s, plan.result, opt.reset);
    try plan.apply(s, true);
}

const Options = struct {
    recurse: bool = false,
    stage: bool = false,
    work: bool = false,
    quiet: bool = false,
    force: bool = false,
    detach: bool = false,
    orphan: bool = false,
    force_log: bool = false,
    source: ?Str = null,
    create: ?Str = null,
    replace: bool = false,
    reset: enum { soft, mixed, hard } = .mixed,
    paths: Paths = .empty,
    sep: ?usize = null,
};
fn parse(s: *State, cmd: Str, args: Args) !Options {
    var o = Options{ .recurse = ci.enabled(s.cfg.get("submodule", "recurse"), false) };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (o.sep != null or !starts(arg, "-") or eq(arg, "-")) {
            try o.paths.append(s.ctx.gpa, arg);
            continue;
        }
        if (eq(arg, "--")) {
            o.sep = o.paths.items.len;
            continue;
        }
        if (eq(arg, "--quiet") or eq(arg, "-q")) {
            o.quiet = true;
            continue;
        }
        if (eq(arg, "--recurse-submodules") or eq(arg, "--no-recurse-submodules")) {
            o.recurse = eq(arg, "--recurse-submodules");
            continue;
        }
        if (eq(cmd, "restore")) {
            if (eq(arg, "--staged") or eq(arg, "-S")) o.stage = true else if (eq(arg, "--worktree") or eq(arg, "-W")) o.work = true else if (eq(arg, "-SW") or eq(arg, "-WS")) {
                o.work = true;
                o.stage = true;
            } else if (starts(arg, "--source=")) o.source = arg[9..] else if (eq(arg, "--source") or eq(arg, "-s")) {
                i += 1;
                if (i >= args.len) return s.usage(cmd);
                o.source = args[i];
            } else return s.usage(cmd);
        } else if (eq(cmd, "reset")) {
            if (starts(arg, "--no-")) {
                try s.ctx.err.print("error: unknown option `{s}'\n", .{arg[2..]});
                return s.usage(cmd);
            }
            if (eq(arg, "--soft")) o.reset = .soft else if (eq(arg, "--hard")) o.reset = .hard else if (eq(arg, "--mixed")) o.reset = .mixed else return s.usage(cmd);
        } else if (eq(cmd, "checkout") and eq(arg, "-l")) {
            o.force_log = true;
        } else if (eq(arg, "--detach") or eq(arg, "-d")) o.detach = true else if (eq(arg, "--force") or eq(arg, "-f") or eq(arg, "--discard-changes")) o.force = true else if (eq(arg, "--orphan") or (eq(cmd, "checkout") and (eq(arg, "-b") or eq(arg, "-lb") or eq(arg, "-B"))) or (eq(cmd, "switch") and (eq(arg, "-c") or eq(arg, "-C") or eq(arg, "--create") or eq(arg, "--force-create")))) {
            if (eq(arg, "-lb")) o.force_log = true;
            o.orphan = eq(arg, "--orphan");
            o.replace = eq(arg, "-B") or eq(arg, "-C") or eq(arg, "--force-create");
            i += 1;
            if (i >= args.len) return s.usage(cmd);
            o.create = args[i];
        } else return s.usage(cmd);
    }
    return o;
}

fn runPorcelain(s: *State, cmd: Str, args: Args) !?Action {
    var o = try parse(s, cmd, args);
    const restore = eq(cmd, "restore");
    const reset = eq(cmd, "reset");
    const checkout = eq(cmd, "checkout");
    var paths = o.paths.items;
    if (!restore) {
        const count = o.sep orelse if (paths.len > 0 and (reset or checkout) and o.create == null and !o.detach and !eq(paths[0], "-") and (refs.resolve(s.repo, paths[0], null) catch null) == null) @as(usize, 0) else @min(paths.len, 1);
        if (reset and count == 0 and paths.len != 0 and o.sep == null) {
            Dir.cwd().access(s.ctx.io, paths[0], .{}) catch return s.fatal("ambiguous argument '{s}': unknown revision or path not in the working tree.\nUse '--' to separate paths from revisions, like this:\n'git <command> [<revision>...] -- [<file>...]'", .{paths[0]});
        }
        if (count > 1) return s.usage(cmd);
        if (count == 1) {
            o.source = paths[0];
            paths = paths[1..];
        }
    }
    if (reset and paths.len == 0) return resetHead(s, o);
    if (restore and paths.len == 0) return s.fatal("you must specify path(s) to restore", .{});
    if (paths.len == 0) return switchHead(s, o, checkout);
    if (eq(cmd, "switch") or o.create != null or o.detach) return s.usage(cmd);
    if (reset and o.reset != .mixed) return s.fatal("Cannot do {s} reset with paths.", .{@tagName(o.reset)});
    if (checkout) {
        o.stage = o.source != null;
        o.work = true;
    }
    if (reset) o.stage = true;
    if (!o.stage) o.work = true;
    if (o.stage and o.source == null) o.source = "HEAD";
    try restorePaths(s, o, paths, checkout, reset);
    return null;
}

fn matches(path: Str, spec: Str) bool {
    return spec.len == 0 or eq(path, spec) or (starts(path, spec) and path.len > spec.len and path[spec.len] == '/');
}
fn restorePaths(s: *State, o: Options, paths: []const Str, overlay: bool, reset: bool) !void {
    const a = s.ctx.gpa;
    const source = if (o.source) |rev| try tree(s, rev) else s.idx;
    const specs = try a.alloc(Str, paths.len);
    const found = try a.alloc(bool, paths.len);
    @memset(found, false);
    for (paths, 0..) |p, i| specs[i] = std.mem.trimEnd(u8, try s.normalize(p), "/");
    var plan = Plan{ .result = .{ .version = s.idx.version } };
    for (try unionPaths(s, &.{ source, s.idx })) |path| {
        const n = source.find(path);
        var selected = false;
        if (!overlay or n != null) for (specs, 0..) |spec, k| {
            if (matches(path, spec)) {
                selected = true;
                found[k] = true;
            }
        };
        if (selected) {
            if (n != null and n.?.stage != 0) {
                try s.ctx.err.print("error: path '{s}' is unmerged\n", .{path});
                return error.Refused;
            }
            try plan.set(s, path, n, o.work);
        } else if (s.idx.find(path)) |e| {
            var i = s.idx.lower(path);
            while (i < s.idx.entries.items.len and eq(s.idx.entries.items[i].path, e.path)) : (i += 1) try plan.result.put(a, s.idx.entries.items[i]);
        }
    }
    if (!reset) for (found, paths) |ok, p| {
        if (!ok) {
            try s.ctx.err.print("error: pathspec '{s}' did not match any file(s) known to git\n", .{p});
            s.code = 1;
        }
    };
    if (s.code != 0) return;
    try plan.apply(s, o.stage);
    if (reset) try reportChanges(s, s.idx, true, o.quiet);
}

fn reportChanges(s: *State, base: Index, mixed: bool, quiet: bool) !void {
    var header = mixed;
    for (try unionPaths(s, &.{ base, s.idx })) |p| {
        const old = base.find(p);
        const i = s.idx.find(p);
        if (i == null) {
            if (!quiet) try s.ctx.out.print("D\t{s}\n", .{p});
            continue;
        }
        if (i.?.flags & index.skip != 0 or i.?.stat.mode == 0o160000) continue;
        const st = try s.stat(p, i);
        const changed = try s.changed(i.?.*, st);
        if (!changed) i.?.stat = st.?;
        if (quiet or (!changed and same(old, i))) continue;
        if (header) {
            try s.ctx.out.writeAll("Unstaged changes after reset:\n");
            header = false;
        }
        const status: u8 = if (st == null) 'D' else if (old == null) 'A' else 'M';
        try s.ctx.out.print("{c}\t{s}\n", .{ status, p });
    }
}

fn resetHead(s: *State, o: Options) !?Action {
    if (o.reset == .soft and merging(s)) return s.fatal("Cannot do a soft reset in the middle of a merge.", .{});
    const name = o.source orelse "HEAD";
    var store_head = refs.Store{ .repo = s.repo };
    const before = (try store_head.follow("HEAD")).value.oid;
    const id = branch.commit(s, name) catch {
        if (before == null and eq(name, "HEAD")) {
            if (o.reset != .soft) try merge(s, null, .{}, .{ .recurse = o.recurse, .reset = true, .work = o.reset == .hard });
            return null;
        }
        return s.fatal("Failed to resolve '{s}' as a valid revision.", .{name});
    };
    if (o.reset != .soft) {
        try merge(s, null, try tree(s, name), .{ .recurse = o.recurse, .reset = true, .work = o.reset == .hard });
        if (o.reset == .mixed) try reportChanges(s, s.idx, true, o.quiet);
    } else for (s.idx.entries.items) |e| if (e.stage != 0) return s.fatal("Cannot do a soft reset in the middle of a merge.", .{});
    return .{ .opt = o, .id = id, .before = before, .name = name, .reset = true };
}

const Action = struct {
    opt: Options,
    id: Oid,
    before: ?Oid,
    name: Str,
    reset: bool = false,
    cur: ?Str = null,
    dest: ?Str = null,
    previous: ?Oid = null,
    advice: bool = false,

    fn finish(x: Action, s: *State) !void {
        const o = x.opt;
        const id = x.id;
        if (x.reset) {
            if (x.before) |orig| try branch.update(s, "updating ORIG_HEAD", &.{.{ .name = "ORIG_HEAD", .new = orig }});
            try branch.update(s, branch.fmt(s, "reset: moving to {s}", .{x.name}), &.{.{ .name = "HEAD", .old = x.before, .new = id }});
            if (o.reset != .soft) for ([_]Str{ "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "AUTO_MERGE", "MERGE_RR", "CHERRY_PICK_HEAD", "REVERT_HEAD" }) |file| {
                s.repo.dir.deleteFile(s.ctx.io, file) catch |err| if (err != error.FileNotFound) return err;
            };
            if (!o.quiet and o.reset == .hard) try s.ctx.out.print("HEAD is now at {s}\n", .{try branch.summary(s, id)});
            return;
        }
        if (o.create) |new| try branch.create(s, new, x.previous, x.name, id, o.force_log);
        var hex: [64]u8 = undefined;
        const from = x.cur orelse (x.before orelse return error.NoHead).hex(&hex);
        const msg = branch.fmt(s, "checkout: moving from {s} to {s}", .{ from, x.dest orelse x.name });
        const change: refs.Update = if (x.dest) |dest| .{ .name = "HEAD", .target = branch.full(s, dest) } else .{ .name = "HEAD", .new = id, .no_deref = true };
        try branch.update(s, msg, &.{change});
        if (o.quiet) return;
        const w = s.ctx.err;
        if (x.cur == null and x.before != null and !x.before.?.eql(id)) try w.print("Previous HEAD position was {s}\n", .{try branch.summary(s, x.before.?)});
        if (x.dest) |dest| {
            const active = eq(x.cur orelse "", dest);
            const label: Str = if (o.create != null) (if (x.previous == null) "Switched to a new branch" else if (active) "Reset branch" else "Switched to and reset branch") else if (active) "Already on" else "Switched to branch";
            try w.print("{s} '{s}'\n", .{ label, dest });
        } else {
            if (x.advice) try w.print(advice, .{x.name});
            try w.print("HEAD is now at {s}\n", .{try branch.summary(s, id)});
        }
    }
};

fn merging(s: *State) bool {
    s.repo.dir.access(s.ctx.io, "MERGE_HEAD", .{}) catch return false;
    return true;
}
fn switchHead(s: *State, o: Options, checkout: bool) !?Action {
    if (!checkout and merging(s)) return s.fatal("cannot switch branch while merging\nConsider \"git merge --quit\" or \"git worktree add\".", .{});
    if (o.detach and o.create != null) return s.usage("switch");
    if (!checkout and o.source == null and o.create == null and !o.detach) return s.fatal("missing branch or commit argument", .{});
    const cur = try branch.current(s);
    var store_head = refs.Store{ .repo = s.repo };
    const before = (try store_head.follow("HEAD")).value.oid;
    const raw = o.source orelse "HEAD";
    const name = if (eq(raw, "-")) try refs.previousBranch(s.repo, "@{-1}") else raw;
    const previous = if (o.create) |new| try branch.check(s, new, o.replace, true) else null;
    if (o.orphan or (before == null and eq(name, "HEAD") and o.create != null)) {
        if (o.orphan and !checkout) {
            if (o.source != null) return s.fatal("invalid reference: {s}", .{name});
            try merge(s, if (before == null) Index{} else try tree(s, "HEAD"), .{}, .{ .recurse = o.recurse, .work = true, .reset = o.force, .porcelain = true });
        } else if (o.orphan and o.source != null) {
            try merge(s, try tree(s, "HEAD"), try tree(s, name), .{ .recurse = o.recurse, .work = true, .reset = o.force, .porcelain = true });
        }
        try branch.update(s, "", &.{.{ .name = "HEAD", .target = branch.full(s, o.create.?) }});
        if (!o.quiet) try s.ctx.err.print("Switched to a new branch '{s}'\n", .{o.create.?});
        return null;
    }
    const id = branch.commit(s, name) catch {
        if (o.create) |new| return s.fatal("'{s}' is not a commit and a branch '{s}' cannot be created from it", .{ name, new });
        return s.fatal("invalid reference: {s}", .{name});
    };
    var dest = o.create;
    if (dest == null and !o.detach) {
        var store = refs.Store{ .repo = s.repo };
        if (refs.valid(branch.full(s, name), false, false) and (try store.follow(branch.full(s, name))).value.oid != null) dest = name else if (!checkout) {
            try s.ctx.err.print("fatal: a branch is expected, got commit '{s}'\n", .{name});
            if (refs.boolean(s.cfg.get("advice", "suggestdetachinghead"), true)) try s.ctx.err.writeAll("hint: If you want to detach HEAD at the commit, try again with the --detach option.\n");
            return error.Reported;
        }
    }
    if (dest) |d| if (try branch.occupied(s, d)) |root| return s.fatal("'{s}' is already used by worktree at '{s}'", .{ d, root });
    const target = try tree(s, name);
    const base = if (before != null) try tree(s, "HEAD") else Index{};
    try merge(s, base, target, .{ .recurse = o.recurse, .work = true, .reset = o.force, .porcelain = true });
    try reportChanges(s, target, false, o.quiet);
    if (o.create == null and !o.detach and eq(name, "HEAD")) return null;
    return .{ .opt = o, .id = id, .before = before, .name = name, .cur = cur, .dest = dest, .previous = previous, .advice = cur != null and !o.detach and refs.boolean(s.cfg.get("advice", "detachedhead"), true) };
}
const advice =
    \\Note: switching to '{s}'.
    \\
    \\You are in 'detached HEAD' state. You can look around, make experimental
    \\changes and commit them, and you can discard any commits you make in this
    \\state without impacting any branches by switching back to a branch.
    \\
    \\If you want to create a new branch to retain commits you create, you may
    \\do so (now or later) by using -c with the switch command. Example:
    \\
    \\  git switch -c <new-branch-name>
    \\
    \\Or undo this operation with:
    \\
    \\  git switch -
    \\
    \\Turn off this advice by setting config variable advice.detachedHead to false
    \\
    \\
;
