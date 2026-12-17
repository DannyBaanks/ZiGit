const std = @import("std");
const ci = @import("cmd_index.zig");
const State = ci.State;
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const index = @import("index.zig");
const refs = @import("refs.zig");
const branch = @import("checkout_branch.zig");
const co = @import("cmd_checkout.zig");
const wt = @import("worktree.zig");
const fmt = branch.fmt;
const eq = wt.eq;
const starts = wt.starts;
const Str = []const u8;
const Args = []const [:0]const u8;
const path = std.fs.path;
const cwd = std.Io.Dir.cwd;
const Oid = @import("object.zig").Oid;

pub fn run(c: *Ctx, cmd: Str, args: Args) void {
    var r = c.openRepo();
    const here = std.process.currentPathAlloc(c.io, c.gpa) catch c.die("cannot get cwd", .{});
    var s = ci.initState(c, &r, here) catch |e| c.die("{t}", .{e});
    s.cfg = @import("cmd_config.zig").read(c, &r) catch |e| c.die("{t}", .{e});
    execute(&s, cmd, args) catch |e| switch (e) {
        error.Reported => c.exit(128),
        error.Usage => c.exit(129),
        error.Refused => c.exit(1),
        else => c.die("{s}: {t}", .{ cmd, e }),
    };
    c.exit(s.code);
}
fn execute(s: *State, cmd: Str, args: Args) !void {
    if (eq(cmd, "sparse-checkout")) return @import("wt_sparse.zig").run(s, args);
    if (!eq(cmd, "worktree")) return @import("wt_files.zig").run(s, cmd, args);
    if (args.len == 0 or eq(args[0], "-h")) return s.usage(cmd);
    const op = args[0];
    const o = try Options.parse(s, op, args[1..]);
    const all = try collect(s, o.expire);
    if (eq(op, "list") and o.args.len == 0) return list(s, all, o);
    if (eq(op, "prune") and o.args.len == 0) return prune(s, all, o);
    if (eq(op, "repair")) return repair(s, all, o.args);
    if (eq(op, "add") and o.args.len >= 1 and o.args.len <= 2) return add(s, all, o);
    if (o.args.len != @as(usize, if (eq(op, "move")) 2 else 1)) return s.usage(cmd);
    const arg = o.args[0];
    const w = try find(s, all, arg);
    const io = s.ctx.io;
    if (eq(op, "lock") or eq(op, "unlock")) {
        if (w.main) return s.fatal("The main working tree cannot be locked or unlocked", .{});
        const file = join(s, w.admin, "locked");
        if (eq(op, "unlock")) {
            if (w.locked == null) return s.fatal("'{s}' is not locked", .{arg});
            return cwd().deleteFile(io, file);
        }
        if (w.locked) |why| return s.fatal("'{s}' is already locked{s}{s}", .{ arg, if (why.len > 0) ", reason: " else "", why });
        return write(s, file, fmt(s, "{s}\n", .{o.reason orelse ""}));
    }
    if (!eq(op, "move") and !eq(op, "remove")) return s.usage(cmd);
    if (w.main) return s.fatal("'{s}' is a main working tree", .{arg});
    if (w.locked) |why| if (o.force < 2) return s.fatal("cannot {s} a locked working tree{s}{s}\nuse '{s} -f -f' to override or unlock first", .{ op, if (why.len == 0) ";" else ", lock reason: ", why, op });
    const dot = join(s, w.root, ".git");
    const present = try exists(s, w.root);
    if (present) {
        // Only operate on a reciprocal link, even for forced removals.
        const marker = try read(s, dot);
        if (!eq(marker, fmt(s, "gitdir: {s}", .{w.admin})) or !eq(try cwd().realPathFileAlloc(io, w.root, s.ctx.gpa), w.root)) return s.fatal("'{s}' is not a working tree", .{arg});
    }
    if (eq(op, "move")) {
        var to = try absolute(s, o.args[1]);
        if (try exists(s, to)) to = join(s, to, path.basename(w.root));
        try available(s, all, to, o.args[1], o.force);
        try cwd().rename(w.root, cwd(), to, io);
        errdefer cwd().rename(to, cwd(), w.root, io) catch {};
        try write(s, join(s, w.admin, "gitdir"), fmt(s, "{s}/.git\n", .{to}));
        return;
    }
    if (present) {
        if (o.force == 0 and try dirty(s, w)) return s.fatal("'{s}' contains modified or untracked files, use --force to delete it", .{arg});
        try cwd().deleteTree(io, w.root);
    }
    try cwd().deleteTree(io, w.admin);
    cwd().deleteDir(io, join(s, all[0].admin, "worktrees")) catch {};
}

const Options = struct {
    args: []const Str = &.{},
    force: usize = 0,
    verbose: bool = false,
    quiet: bool = false,
    dry: bool = false,
    porcelain: bool = false,
    nul: bool = false,
    detach: bool = false,
    guess: ?bool = null,
    track: ?bool = null,
    orphan: bool = false,
    checkout: bool = true,
    lock: bool = false,
    reason: ?Str = null,
    new: ?Str = null,
    reset: bool = false,
    expire: u64 = std.math.maxInt(u64),
    fn parse(s: *State, op: Str, args: Args) !Options {
        var o = Options{};
        var pos: wt.Names = .empty;
        var end = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const v = args[i];
            if (end or !starts(v, "-") or v.len == 1) {
                try pos.append(s.ctx.gpa, v);
                continue;
            }
            if (eq(v, "--")) {
                end = true;
                continue;
            }
            if (eq(v, "--guess-remote") or eq(v, "--no-guess-remote")) {
                o.guess = eq(v, "--guess-remote");
                continue;
            }
            if (eq(v, "--track") or eq(v, "--no-track")) {
                o.track = eq(v, "--track");
                continue;
            }
            if (eq(v, "--verbose") or eq(v, "-v")) o.verbose = true else if (eq(v, "--quiet") or eq(v, "-q")) o.quiet = true else if (eq(v, "--force") or eq(v, "-f")) o.force += 1 else if (eq(v, "-ff")) o.force += 2 else if (eq(v, "--dry-run") or eq(v, "-n")) o.dry = true else if (eq(v, "--porcelain")) o.porcelain = true else if (eq(v, "-z")) o.nul = true else if (eq(v, "--detach") or eq(v, "-d")) o.detach = true else if (eq(v, "--orphan")) o.orphan = true else if (eq(v, "--no-checkout")) o.checkout = false else if (eq(v, "--checkout")) o.checkout = true else if (eq(v, "--lock")) o.lock = true else if (starts(v, "--reason=")) o.reason = v[9..] else if (starts(v, "--expire=")) o.expire = try @import("cmd_maint.zig").expire(s.ctx, v[9..]) else if (eq(v, "--reason") or eq(v, "--expire") or starts(v, "-b") or starts(v, "-B")) {
                const value = if (v.len > 2 and v[1] != '-') v[2..] else blk: {
                    i += 1;
                    if (i >= args.len) return s.usage(op);
                    break :blk args[i];
                };
                if (eq(v, "--reason")) o.reason = value else if (eq(v, "--expire")) o.expire = try @import("cmd_maint.zig").expire(s.ctx, value) else {
                    if (o.new != null) return s.fatal("options '-b', '-B', and '--detach' cannot be used together", .{});
                    o.new = value;
                    o.reset = v[1] == 'B';
                }
            } else return s.usage(op);
        }
        o.args = pos.items;
        if (o.dry and !eq(op, "prune")) return s.usage(op);
        return o;
    }
};
fn join(s: *State, a: Str, b: Str) Str {
    return fmt(s, "{s}/{s}", .{ a, b });
}
fn absolute(s: *State, arg: Str) !Str {
    if (arg.len == 0) return error.InvalidPath;
    return path.resolve(s.ctx.gpa, &.{ try std.process.currentPathAlloc(s.ctx.io, s.ctx.gpa), arg });
}
fn read(s: *State, file: Str) !Str {
    return std.mem.trimEnd(u8, try cwd().readFileAlloc(s.ctx.io, file, s.ctx.gpa, .limited(65536)), "\r\n");
}
fn exists(s: *State, file: Str) !bool {
    _ = cwd().statFile(s.ctx.io, file, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return false,
        else => return e,
    };
    return true;
}
pub fn write(s: *State, file: Str, data: Str) !void {
    var l = try index.Lock.acquire(s.ctx.io, fmt(s, "{s}.lock", .{file}), file);
    defer l.deinit(s.ctx.io);
    try l.commit(s.ctx.io, data);
}
const Tree = struct {
    root: Str,
    admin: Str,
    main: bool = false,
    bare: bool = false,
    locked: ?Str = null,
    stale: ?Str = null,
    fn less(_: void, a: Tree, b: Tree) bool {
        return wt.less({}, a.root, b.root) or (eq(a.root, b.root) and wt.less({}, a.admin, b.admin));
    }
    fn repo(w: Tree, s: *State) !Repo {
        var r = s.repo.*;
        r.dir = try cwd().openDir(r.io, w.admin, .{ .follow_symlinks = false });
        r.path = w.admin;
        r.common = if (w.main) null else .{ .dir = s.repo.commonDir(), .path = @import("attr.zig").commonPath(s.repo) };
        r.gitfile_root = w.root;
        return r;
    }
};
fn collect(s: *State, expire: u64) ![]Tree {
    const io = s.ctx.io;
    const a = s.ctx.gpa;
    const common = @import("attr.zig").commonPath(s.repo);
    var result: std.ArrayList(Tree) = .empty;
    const bare = refs.boolean(s.cfg.get("core", "bare"), false);
    try result.append(a, .{ .main = true, .bare = bare, .admin = common, .root = if (!bare and eq(path.basename(common), ".git")) path.dirname(common).? else common });
    var d = s.repo.commonDir().openDir(io, "worktrees", .{ .iterate = true, .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return result.items,
        else => return e,
    };
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        const admin = join(s, join(s, common, "worktrees"), entry.name);
        var w = Tree{ .admin = admin, .root = "" };
        if (entry.kind != .directory) w.stale = "not a valid directory" else {
            w.locked = read(s, join(s, admin, "locked")) catch |e| switch (e) {
                error.FileNotFound => null,
                else => return e,
            };
            const target = read(s, join(s, admin, "gitdir")) catch |e| blk: {
                w.stale = if (e == error.FileNotFound) "gitdir file does not exist" else "unable to read gitdir file";
                break :blk "";
            };
            if (target.len == 0) w.stale = w.stale orelse "invalid gitdir file" else {
                if (path.isAbsolute(target) and eq(path.basename(target), ".git")) w.root = path.dirname(target) orelse "";
                if (!try exists(s, target)) {
                    const stamp = if (cwd().statFile(io, join(s, admin, "index"), .{})) |st| @divFloor(st.mtime.nanoseconds, std.time.ns_per_s) else |_| 0;
                    if (stamp <= expire) w.stale = "gitdir file points to non-existent location";
                }
            }
        }
        if (w.locked != null) w.stale = null;
        try result.append(a, w);
    }
    std.mem.sort(Tree, result.items[1..], {}, Tree.less);
    return result.items;
}
fn find(s: *State, all: []Tree, arg: Str) !Tree {
    const full = try absolute(s, arg);
    var match: ?Tree = null;
    var n: usize = 0;
    for (all) |w| {
        if (eq(w.root, full)) return w;
        if (std.mem.endsWith(u8, w.root, fmt(s, "/{s}", .{arg}))) {
            match = w;
            n += 1;
        }
    }
    if (n == 1) return match.?;
    return s.fatal("'{s}' is not a working tree", .{arg});
}
fn prune(s: *State, all: []Tree, o: Options) !void {
    for (all[1..], 1..) |w, i| {
        if (w.locked != null) continue;
        const why = w.stale orelse if (w.root.len > 0 and (eq(w.root, all[0].root) or eq(w.root, all[i - 1].root))) "duplicate entry" else continue;
        if (o.dry or o.verbose) try s.ctx.err.print("Removing worktrees/{s}: {s}\n", .{ path.basename(w.admin), why });
        if (!o.dry) try cwd().deleteTree(s.ctx.io, w.admin);
    }
    if (!o.dry) cwd().deleteDir(s.ctx.io, join(s, all[0].admin, "worktrees")) catch {};
}
fn list(s: *State, all: []Tree, o: Options) !void {
    if (o.nul and !o.porcelain) return s.fatal("the option '-z' requires '--porcelain'", .{});
    if (o.verbose and o.porcelain) return s.fatal("options '--verbose' and '--porcelain' cannot be used together", .{});
    var width: usize = 0;
    for (all) |w| width = @max(width, w.root.len);
    const out = s.ctx.out;
    const sep: u8 = if (o.nul) 0 else '\n';
    for (all) |w| {
        if (w.root.len == 0) continue;
        var r = try w.repo(s);
        defer r.dir.close(r.io);
        var store = refs.Store{ .repo = &r };
        const ref = (store.raw("HEAD") catch {
            var zeros: [64]u8 = undefined;
            if (o.porcelain) try out.print("worktree {s}{c}HEAD {s}{c}{c}", .{ w.root, sep, (Oid{ .algo = r.algo }).hex(&zeros), sep, sep }) else try out.print("{s}  (error)\n", .{w.root});
            continue;
        }).target;
        const id = (try store.follow("HEAD")).value.oid orelse Oid{ .algo = r.algo };
        var buf: [64]u8 = undefined;
        const label: Str = if (w.locked != null) "locked" else "prunable";
        const reason = w.locked orelse w.stale;
        if (o.porcelain) {
            try out.print("worktree {s}{c}", .{ w.root, sep });
            if (w.bare) try out.print("bare{c}", .{sep}) else {
                try out.print("HEAD {s}{c}", .{ id.hex(&buf), sep });
                if (ref) |name| try out.print("branch {s}{c}", .{ name, sep }) else try out.print("detached{c}", .{sep});
            }
            if (reason) |why| {
                try out.writeAll(label);
                if (why.len != 0) {
                    try out.writeByte(' ');
                    if (o.nul) try out.writeAll(why) else try ci.quoted(out, why, true);
                }
                try out.writeByte(sep);
            }
        } else {
            try out.writeAll(w.root);
            try out.splatByteAll(' ', width - w.root.len + 2);
            if (w.bare) try out.writeAll("(bare)") else {
                try out.print("{s} ", .{branch.short(s, id)});
                if (ref) |name| try out.print("[{s}]", .{if (starts(name, "refs/heads/")) name[11..] else name}) else try out.writeAll("(detached HEAD)");
            }
            if (reason) |why| {
                if (o.verbose and why.len > 0) try out.print("\n\t{s}: {s}", .{ label, why }) else try out.print(" {s}", .{label});
            }
        }
        try out.writeByte(sep);
    }
}
fn available(s: *State, all: []Tree, root: Str, arg: Str, force: usize) !void {
    if (try exists(s, root)) {
        var dir = cwd().openDir(s.ctx.io, root, .{ .iterate = true, .follow_symlinks = false }) catch return s.fatal("'{s}' already exists", .{arg});
        defer dir.close(s.ctx.io);
        var it = dir.iterate();
        if (try it.next(s.ctx.io) != null) return s.fatal("'{s}' already exists", .{arg});
    }
    for (all[1..]) |w| if (eq(root, w.root)) {
        if (force == 0 or (force == 1 and w.locked != null)) return s.fatal("'{s}' is a missing but already registered worktree;\nuse 'add -f' to override, or 'prune' or 'remove' to clear", .{arg});
        try cwd().deleteTree(s.ctx.io, w.admin);
    };
}
fn add(s: *State, all: []Tree, o: Options) !void {
    const arg = o.args[0];
    const root = try absolute(s, arg);
    const io = s.ctx.io;
    const base = path.basename(root);
    if (o.detach and o.new != null) return s.fatal("options '-b', '-B', and '--detach' cannot be used together", .{});
    if (o.detach and o.orphan) return s.fatal("options '--orphan', and '--detach' cannot be used together", .{});
    if (o.orphan and o.args.len > 1) return s.fatal("'--orphan' and '<commit-ish>' cannot be used together", .{});
    if (o.reason != null and !o.lock) return s.fatal("the option '--reason' requires '--lock'", .{});
    var store = refs.Store{ .repo = s.repo };
    var src: Str = if (o.args.len > 1) o.args[1] else "HEAD";
    if (eq(src, "-")) src = try refs.previousBranch(s.repo, "@{-1}");
    const implicit = o.args.len == 1 and !o.detach and o.new == null;
    const candidate = o.new orelse if (implicit) base else src;
    const ref = branch.full(s, candidate);
    const old = if (refs.valid(ref, false, false)) (try store.follow(ref)).value.oid else null;
    var orphan = o.orphan;
    if (implicit and old != null) src = candidate;
    var remote: ?Str = null;
    var configured = false;
    const guess = implicit and (o.guess orelse refs.boolean(s.cfg.get("worktree", "guessRemote"), false));
    if (old == null and !o.detach and !orphan and (guess or (o.new == null and !implicit and store.lookup(src) == null))) {
        var ambiguous = false;
        for (s.cfg.entries.items) |e| {
            if (!starts(e.name, "remote.") or !eq(e.key, "url")) continue;
            configured = true;
            const name = e.name[7 .. e.name.len - 4];
            if ((try store.follow(fmt(s, "refs/remotes/{s}/{s}", .{ name, candidate }))).value.oid == null) continue;
            if (eq(name, s.cfg.get("checkout", "defaultRemote") orelse "")) {
                remote = name;
                ambiguous = false;
                break;
            }
            if (remote != null) ambiguous = true;
            remote = name;
        }
        if (ambiguous) remote = null;
        if (remote) |name| src = fmt(s, "{s}/{s}", .{ name, candidate });
    }
    const zero = Oid{ .algo = s.repo.algo };
    const id = if (orphan) zero else branch.commit(s, src) catch blk: {
        if (o.args.len == 1 and eq(src, "HEAD") and (try store.follow("HEAD")).value.oid == null) {
            const local = for (try store.list()) |r| {
                if (starts(r.name, "refs/heads/")) break true;
            } else false;
            if (!local and !o.detach) {
                if (guess and configured and o.force == 0) return s.fatal("No local or remote refs exist despite at least one remote\npresent, stopping; use 'add -f' to override or fetch a remote first", .{});
                orphan = true;
                if (!o.quiet) try s.ctx.err.writeAll("No possible source branch, inferring '--orphan'\n");
                break :blk zero;
            }
            if (!o.quiet) {
                const head = join(s, s.repo.path, "HEAD");
                if (local) try s.ctx.err.print("warning: HEAD points to an invalid (or orphaned) reference.\nHEAD path: '{s}'\nHEAD contents: '{s}'\n", .{ head, try read(s, head) });
                if (refs.boolean(s.cfg.get("advice", "worktreeAddOrphan"), true))
                    try s.ctx.err.print("hint: If you meant to create a worktree containing a new orphan branch\nhint: (branch with no commits) for this repository, you can do so\nhint: using the --orphan flag:\nhint: \nhint:     git worktree add --orphan {s}{s}\nhint: \nhint: Disable this message with \"git config advice.worktreeAddOrphan false\"\n", .{ if (o.new != null) fmt(s, "-b {s} ", .{candidate}) else "", arg });
            }
        }
        return s.fatal("invalid reference: {s}", .{src});
    };
    if (orphan and (!o.checkout or (o.track orelse false))) return s.fatal("'--orphan' and '{s}' cannot be used together", .{if (o.checkout) "--track" else "--no-checkout"});
    const create = o.new != null or orphan or remote != null or (implicit and old == null);
    const detached = o.detach or (!create and old == null);
    if (!detached and (!create or o.reset or orphan) and o.force == 0) {
        for (all) |w| {
            if (w.bare or w.root.len == 0) continue;
            const head = read(s, join(s, w.admin, "HEAD")) catch continue;
            if (eq(head, fmt(s, "ref: {s}", .{ref})) and o.reset) return s.fatal("'{s}' is already used by worktree at '{s}'", .{ candidate, w.root });
        }
    }
    if (!o.quiet) {
        const err = s.ctx.err;
        if (detached) try err.print("Preparing worktree (detached HEAD {s})\n", .{branch.short(s, id)}) else if (o.reset and old != null) try err.print("Preparing worktree (resetting branch '{s}'; was at {s})\n", .{ candidate, branch.short(s, old.?) }) else try err.print("Preparing worktree ({s} '{s}')\n", .{ if (create) "new branch" else "checking out", candidate });
    }
    if (create and !orphan) _ = try branch.check(s, candidate, o.reset, false);
    if (orphan and !refs.valid(ref, false, false)) return s.fatal("'{s}' is not a valid branch name", .{candidate});
    try available(s, all, root, arg, o.force);
    if (!detached and (!orphan or old != null) and o.force == 0) {
        const peer = try branch.occupied(s, candidate);
        const used = peer orelse if (!all[0].bare and eq(try branch.current(s) orelse "", candidate)) s.root else null;
        if (used) |p| return s.fatal("'{s}' is already used by worktree at '{s}'", .{ candidate, p });
    }
    if (orphan and old != null) return s.fatal("a branch named '{s}' already exists", .{candidate});
    var child = s.*;
    child.root = root;
    child.prefix = "";
    child.idx = if (o.checkout and !orphan) try co.tree(s, src) else .{};
    const parent = join(s, all[0].admin, "worktrees");
    try cwd().createDirPath(io, parent);
    errdefer cwd().deleteDir(io, parent) catch {};
    var slug = base;
    while (std.mem.endsWith(u8, slug, ".lock")) slug = slug[0 .. slug.len - 5];
    var safe: std.ArrayList(u8) = .empty;
    for (slug, 0..) |ch, k| {
        if (ch == '.' and k != 0 and slug[k - 1] == '.') continue;
        try safe.append(s.ctx.gpa, if ((k == 0 and ch == '.') or ch <= 32 or ch == 127 or std.mem.indexOfScalar(u8, "~^:?*[\\", ch) != null) '-' else ch);
    }
    if (safe.items.len == 0) try safe.append(s.ctx.gpa, '-');
    var admin = join(s, parent, safe.items);
    var serial: usize = 0;
    while (true) {
        cwd().createDir(io, admin, .default_dir) catch |e| switch (e) {
            error.PathAlreadyExists => {
                serial += 1;
                admin = fmt(s, "{s}/{s}{d}", .{ parent, safe.items, serial });
                continue;
            },
            else => return e,
        };
        break;
    }
    errdefer cwd().deleteTree(io, admin) catch {};
    try write(s, join(s, admin, "locked"), if (o.lock) fmt(s, "{s}\n", .{o.reason orelse "added with --lock"}) else "initializing\n");
    if (refs.boolean(s.cfg.get("extensions", "worktreeConfig"), false)) {
        const config = @import("config.zig");
        const data = s.repo.dir.readFileAlloc(io, "config.worktree", s.ctx.gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => "",
            else => return e,
        };
        if (data.len != 0) {
            const cfg = try config.parse(s.ctx.gpa, data);
            var output: std.ArrayList(u8) = .empty;
            var at: usize = 0;
            for (cfg.entries.items) |e| {
                if (eq(e.name, "core.worktree") or (eq(e.name, "core.bare") and refs.boolean(e.value, false))) {
                    try output.appendSlice(s.ctx.gpa, data[at..e.start]);
                    at = e.end;
                }
            }
            try output.appendSlice(s.ctx.gpa, data[at..]);
            try write(s, join(s, admin, "config.worktree"), output.items);
        }
    }
    const existed = try exists(s, root);
    if (!existed) try cwd().createDirPath(io, root);
    errdefer if (!existed) cwd().deleteDir(io, root) catch {};
    const dot = join(s, root, ".git");
    try write(s, dot, fmt(s, "gitdir: {s}\n", .{admin}));
    errdefer cwd().deleteFile(io, dot) catch {};
    try write(s, join(s, admin, "gitdir"), fmt(s, "{s}\n", .{dot}));
    try write(s, join(s, admin, "commondir"), "../..\n");
    var buf: [64]u8 = undefined;
    const hex = id.hex(&buf);
    try write(s, join(s, admin, "HEAD"), if (detached) fmt(s, "{s}\n", .{hex}) else fmt(s, "ref: {s}\n", .{ref}));
    if (!orphan) {
        if (o.checkout) try write(s, join(s, admin, "ORIG_HEAD"), fmt(s, "{s}\n", .{hex}));
        if (refs.boolean(s.cfg.get("core", "logallrefupdates"), !all[0].bare)) {
            var tx = try @import("cmd_refs.zig").transaction(s.ctx, s.repo, "", false);
            defer tx.deinit();
            const who = tx.ident;
            const ident = fmt(s, "{s} <{s}> {s}", .{ who.name, who.email, who.date });
            var z: [64]u8 = undefined;
            const reset = if (o.checkout and !detached) fmt(s, "{s} {s} {s}\treset: moving to HEAD\n", .{ hex, hex, ident }) else "";
            try cwd().createDir(io, join(s, admin, "logs"), .default_dir);
            try write(s, join(s, admin, "logs/HEAD"), fmt(s, "{s} {s} {s}\n{s}", .{ zero.hex(&z), hex, ident, reset }));
        }
    }
    var rules = try @import("wt_sparse.zig").copy(s, admin);
    var made: usize = 0;
    errdefer for (child.idx.entries.items[0..made]) |e| {
        if (e.flags & index.skip != 0) continue;
        const file = join(s, root, e.path);
        if (e.stat.mode == 0o160000) cwd().deleteDir(io, file) catch {} else cwd().deleteFile(io, file) catch {};
        var dir = path.dirname(file).?;
        while (dir.len > root.len) : (dir = path.dirname(dir).?) cwd().deleteDir(io, dir) catch break;
    };
    if (o.checkout) {
        for (child.idx.entries.items) |*e| {
            if (rules) |*r| if (!try r.includes(e.path)) {
                e.flags |= index.skip;
                made += 1;
                continue;
            };
            try co.materialize(&child, e.*, try child.workPath(e.path), false, false);
            made += 1;
            try co.refresh(&child, e);
        }
        try write(s, join(s, admin, "index"), try child.idx.encode(s.ctx.gpa, s.repo.algo));
    }
    if (!o.lock) try cwd().deleteFile(io, join(s, admin, "locked"));
    if (create and !orphan) try branch.create(s, candidate, old, src, id, false);
    if (create and !orphan and (o.track orelse true)) {
        const start = store.lookup(src);
        if (start) |m| {
            const is_remote = starts(m.name, "refs/remotes/");
            if (is_remote or ((o.track orelse false) and starts(m.name, "refs/heads/"))) {
                const upstream = if (is_remote) m.name[13..] else m.name[11..];
                const split = std.mem.indexOfScalar(u8, upstream, '/') orelse upstream.len;
                const file = join(s, all[0].admin, "config");
                const set = @import("cmd_config.zig").setFile;
                try set(s.ctx, file, try s.ctx.gpa.dupeZ(u8, fmt(s, "branch.{s}.remote", .{candidate})), if (is_remote) upstream[0..split] else ".");
                try set(s.ctx, file, try s.ctx.gpa.dupeZ(u8, fmt(s, "branch.{s}.merge", .{candidate})), branch.full(s, if (is_remote and split < upstream.len) upstream[split + 1 ..] else upstream));
                if (!o.quiet) try s.ctx.out.print("branch '{s}' set up to track '{s}'.\n", .{ candidate, upstream });
            }
        }
    }
    if (!o.quiet and o.checkout and !orphan) try s.ctx.out.print("HEAD is now at {s}\n", .{try branch.summary(s, id)});
    if (o.checkout and !orphan) {
        try @import("sign_hooks.zig").checkout(&child, null, id, true);
        s.code = child.code;
    }
}
fn dirty(s: *State, w: Tree) !bool {
    var r = try w.repo(s);
    defer r.dir.close(r.io);
    var child = try ci.initState(s.ctx, &r, w.root);
    child.root = w.root;
    child.cfg = try @import("cmd_config.zig").read(s.ctx, &r);
    try loadIndex(&child, join(s, w.admin, "index"));
    const head = try wt.Head.read(&child);
    if (child.idx.entries.items.len != head.tree.entries.items.len) return true;
    for (child.idx.entries.items, head.tree.entries.items) |*e, h| {
        if (e.stage != 0 or !eq(e.path, h.path) or !wt.same(e.*, h) or e.stat.mode == 0o160000) return true;
        const st = try wt.stat(&child, e);
        if (st == null and e.flags & index.skip != 0) continue;
        if (try child.changed(e.*, st)) return true;
    }
    var scan = wt.Scan{ .matcher = try @import("ignore.zig").Matcher.init(&child), .paths = &.{} };
    try scan.run();
    return scan.files.items.len != 0;
}
pub fn loadIndex(s: *State, file: Str) !void {
    const bytes = cwd().readFileAlloc(s.ctx.io, file, s.ctx.gpa, .unlimited) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return e,
    };
    s.idx = try index.Index.decode(s.ctx.gpa, s.repo.algo, bytes, s.ctx.err);
}
fn repair(s: *State, all: []Tree, args: []const Str) !void {
    const roots = if (args.len > 0) args else &[_]Str{s.repo.gitfile_root orelse all[0].root};
    for (roots) |arg| {
        const root = try absolute(s, arg);
        if (eq(root, all[0].root)) continue;
        if (!try exists(s, root)) return s.fatal("not a valid path: {s}", .{arg});
        const dot = join(s, root, ".git");
        const data = read(s, dot) catch return s.fatal(".git is not a file: {s}", .{dot});
        if (!starts(data, "gitdir: ")) return s.fatal(".git file broken: {s}", .{dot});
        const target = data[8..];
        for (all[1..]) |*w| {
            if (!eq(w.admin, target) and !(std.mem.endsWith(u8, target, fmt(s, "/worktrees/{s}", .{path.basename(w.admin)})) and !try exists(s, target) and !try exists(s, w.root))) continue;
            if (!try exists(s, join(s, w.admin, "HEAD"))) continue;
            if (!eq(w.root, root)) {
                const file = join(s, w.admin, "gitdir");
                try s.ctx.err.print("repair: gitdir {s}: {s}\n", .{ if (w.root.len == 0) "unreadable" else "incorrect", file });
                try write(s, file, fmt(s, "{s}\n", .{dot}));
                w.root = root;
            }
            break;
        } else return s.fatal(".git file does not reference a repository: {s}", .{dot});
    }
    for (all[1..]) |w| {
        if (w.root.len == 0 or !try exists(s, w.root) or eq(w.root, all[0].root)) continue;
        if ((try cwd().statFile(s.ctx.io, w.root, .{ .follow_symlinks = false })).kind != .directory) return s.fatal("not a directory: {s}", .{w.root});
        const dot = join(s, w.root, ".git");
        if (try exists(s, dot) and (try cwd().statFile(s.ctx.io, dot, .{ .follow_symlinks = false })).kind != .file) return s.fatal(".git is not a file: {s}", .{dot});
        const data = read(s, dot) catch "";
        const expected = fmt(s, "gitdir: {s}", .{w.admin});
        if (eq(data, expected)) continue;
        try s.ctx.err.print("repair: .git file {s}: {s}\n", .{ if (starts(data, "gitdir: ") and try exists(s, data[8..])) "incorrect" else "broken", dot });
        try write(s, dot, fmt(s, "{s}\n", .{expected}));
    }
}
