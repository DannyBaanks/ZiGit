//! Repository initialization. Resolve --separate-git-dir before changing
//! the base for relative GIT_DIR and GIT_WORK_TREE paths.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const repo = @import("repo.zig");
const refs = @import("refs.zig");
const Lock = @import("index.zig").Lock;
const cli = @import("cli_init.zig");
const Algo = @import("object.zig").Algo;
const Str = []const u8;
const path = std.fs.path;
const cwd = std.Io.Dir.cwd;
const usage = "git init [--bare] [-q] [-b <branch-name>] [<directory>]";

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn exists(ctx: *Ctx, p: Str) bool {
    cwd().access(ctx.io, p, .{}) catch return false;
    return true;
}

fn publish(ctx: *Ctx, file: Str, data: Str) !void {
    var lock = try Lock.acquire(ctx.io, try std.mem.concat(ctx.gpa, u8, &.{ file, ".lock" }), file);
    defer lock.deinit(ctx.io);
    if (!exists(ctx, file)) try lock.commit(ctx.io, data);
}

pub fn run(ctx: *Ctx, args: []const [:0]const u8) void {
    execute(ctx, args) catch |err| switch (err) {
        error.Reported => ctx.exit(128),
        else => ctx.die("init: {t}", .{err}),
    };
}

pub fn execute(ctx: *Ctx, args: []const [:0]const u8) !void {
    const a = ctx.gpa;
    const io = ctx.io;
    var template: ?Str = null;
    var shared: ?Str = null;
    var quiet = false;
    var bare = false;
    var branch: ?Str = null;
    var separate: ?Str = null;
    var format: ?Algo = null;
    var target: ?Str = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--quiet") or eq(arg, "-q")) {
            quiet = true;
            continue;
        }
        if (eq(arg, "--shared") or std.mem.startsWith(u8, arg, "--shared=")) {
            shared = if (arg.len == 8) "group" else arg[9..];
            continue;
        }
        if (eq(arg, "--bare")) {
            bare = true;
            continue;
        }
        if (!std.mem.startsWith(u8, arg, "-")) {
            if (target != null) ctx.usage(usage);
            target = arg;
            continue;
        }
        const short = std.mem.startsWith(u8, arg, "-b") or std.mem.startsWith(u8, arg, "-qb");
        if (short and arg[1] == 'q') quiet = true;
        const n = if (short) @as(usize, if (arg[1] == 'q') 3 else 2) else std.mem.indexOfScalar(u8, arg, '=') orelse arg.len;
        const name = arg[0..n];
        const val: Str = if (n < arg.len) arg[n + @as(usize, @intFromBool(!short)) ..] else blk: {
            i += 1;
            if (i >= args.len) ctx.usage(usage);
            break :blk args[i];
        };
        if (short or eq(name, "--initial-branch")) {
            branch = val;
        } else if (eq(name, "--template")) {
            template = val;
        } else if (eq(name, "--separate-git-dir")) {
            separate = val;
        } else if (eq(name, "--object-format")) {
            format = std.meta.stringToEnum(Algo, val) orelse ctx.die("unknown hash algorithm '{s}'", .{val});
        } else ctx.usage(usage);
    }
    if (bare and separate != null) ctx.die("options '--separate-git-dir' and '--bare' cannot be used together", .{});
    const git_dir = if (bare and target != null) null else ctx.env.get("GIT_DIR");
    const work_tree = ctx.env.get("GIT_WORK_TREE");
    if (work_tree != null and (git_dir == null or bare)) ctx.die("GIT_WORK_TREE (or --work-tree=<directory>) not allowed without specifying GIT_DIR (or --git-dir=<directory>)", .{});
    const here = try std.process.currentPathAlloc(io, a);
    if (target) |t| try cwd().createDirPath(io, t);
    const base = try cwd().realPathFileAlloc(io, target orelse ".", a);
    const requested = try path.resolve(a, &.{ base, git_dir orelse if (bare) @as(Str, ".") else ".git" });
    const entry: Str = cwd().realPathFileAlloc(io, requested, a) catch |e| switch (e) {
        error.FileNotFound => requested,
        else => return e,
    };
    if (work_tree == null and !eq(path.basename(requested), ".git") and git_dir != null) bare = true;
    if (bare and separate != null) ctx.die("--separate-git-dir incompatible with bare repository", .{});
    var original = try repo.readGitfile(io, a, path.dirname(entry) orelse "/", entry) orelse entry;
    if (!eq(original, entry)) {
        var admin = try cwd().openDir(io, original, .{});
        defer admin.close(io);
        if (try @import("refs_worktree.zig").openCommon(io, a, admin, original)) |common| {
            defer common.dir.close(io);
            if (separate != null) ctx.die("--separate-git-dir incompatible with linked worktree", .{});
            original = common.path;
        }
    }
    const dest = if (separate) |d| try path.resolve(a, &.{ here, d }) else original;
    const cfg = try @import("cmd_config.zig").read(ctx, null);
    const local = if (cwd().readFileAlloc(io, try path.join(a, &.{ original, "config" }), a, .unlimited)) |data| try @import("config.zig").parsePrefix(a, data) else |_| @import("config.zig").Config{};
    const sharing = cli.Shared.parse(ctx, shared orelse local.get("core", "sharedrepository") orelse cfg.get("core", "sharedrepository"));
    const source = if (exists(ctx, original)) original else dest;
    const head_path = try path.join(a, &.{ source, "HEAD" });
    const reinit = exists(ctx, head_path);
    const algo = format orelse if (ctx.env.get("GIT_DEFAULT_HASH")) |name| std.meta.stringToEnum(Algo, name) orelse ctx.die("unknown hash algorithm '{s}'", .{name}) else .sha1;
    if (reinit) {
        if (format) |want| {
            var env = std.process.Environ.Map.init(a);
            try env.put("GIT_DIR", source);
            var failure: repo.OpenFailure = .{};
            var existing = try repo.open(io, a, &env, &failure);
            defer existing.deinit();
            if (existing.algo != want) ctx.die("attempt to reinitialize repository with different hash", .{});
        }
        if (branch) |ignored| try ctx.err.print("warning: re-init: ignored --initial-branch={s}\n", .{ignored});
    }
    const override = ctx.env.get("GIT_TEST_DEFAULT_INITIAL_BRANCH_NAME") orelse "";
    const default = if (override.len > 0) override else cfg.get("init", "defaultBranch");
    const b = branch orelse default orelse "master";
    const ref = try std.mem.concat(a, u8, &.{ "refs/heads/", b });
    if (!reinit and !refs.valid(ref, false, false)) {
        if (branch == null) ctx.die("invalid branch name: init.defaultBranch = {s}", .{b});
        ctx.die("invalid initial branch name: '{s}'", .{b});
    }
    var link: ?Lock = null;
    defer if (link) |*l| l.deinit(io);
    var moved = false;
    errdefer if (moved) cwd().rename(dest, cwd(), original, io) catch {};
    if (separate != null and !eq(original, dest)) {
        link = try Lock.acquire(io, try std.mem.concat(a, u8, &.{ entry, ".lock" }), entry);
        if (exists(ctx, original)) {
            if (!reinit) return error.InvalidRepository;
            try cwd().rename(original, cwd(), dest, io);
            moved = true;
        }
    }
    try cwd().createDirPath(io, dest);
    var gd = try cwd().openDir(io, dest, .{ .iterate = sharing != null });
    defer gd.close(io);
    for ([_]Str{ "branches", "hooks", "info", "objects/info", "objects/pack", "refs/heads", "refs/tags" }) |d| try gd.createDirPath(io, d);
    try cli.templates(ctx, dest, template orelse ctx.env.get("GIT_TEMPLATE_DIR") orelse cfg.get("init", "templatedir"));
    if (sharing) |sh| {
        try sh.directory(ctx, gd);
        for ([_]Str{ "objects", "objects/info", "objects/pack", "refs", "refs/heads", "refs/tags" }) |d| {
            var sub = try gd.openDir(io, d, .{ .iterate = true, .follow_symlinks = false });
            defer sub.close(io);
            try sh.directory(ctx, sub);
        }
    }
    if (!reinit) {
        if (!quiet and branch == null and default == null and refs.boolean(cfg.get("advice", "defaultBranchName"), true)) try ctx.err.writeAll(hint);
        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        try w.print("[core]\n\trepositoryformatversion = {d}\n\tfilemode = true\n\tbare = {}\n", .{ @intFromBool(algo == .sha256), bare });
        if (!bare) try w.writeAll("\tlogallrefupdates = true\n");
        if (work_tree) |t| {
            const tree = try path.resolve(a, &.{ base, t });
            if (!eq(path.basename(entry), ".git") or !eq(path.dirname(entry) orelse "", tree)) try @import("config_edit.zig").assignment(w, "worktree", tree);
        }
        if (sharing) |sh| try w.print("\tsharedrepository = {s}\n[receive]\n\tdenyNonFastforwards = true\n", .{sh.value});
        if (algo == .sha256) try w.writeAll("[extensions]\n\tobjectformat = sha256\n");
        try publish(ctx, try path.join(a, &.{ dest, "config" }), out.written());
        try publish(ctx, try path.join(a, &.{ dest, "HEAD" }), try std.fmt.allocPrint(a, "ref: {s}\n", .{ref}));
    }
    if (!reinit) if (sharing) |sh| {
        for ([_]Str{ "config", "HEAD" }) |f| try gd.setFilePermissions(io, f, @import("repo.zig").permissionsFromMode(sh.mode), .{ .follow_symlinks = false });
    };
    if (moved and !eq(requested, entry)) {
        try @import("cmd_config.zig").setFile(ctx, try path.join(a, &.{ dest, "config" }), "core.worktree", base);
    }
    if (link) |*l| try l.commit(io, try std.fmt.allocPrint(a, "gitdir: {s}\n", .{dest}));
    if (!quiet) try ctx.out.print("{s}{s} Git repository in {s}/\n", .{ if (reinit) @as(Str, "Reinitialized existing") else "Initialized empty", if (sharing != null) @as(Str, " shared") else "", dest });
}

const hint =
    "hint: Using 'master' as the name for the initial branch. This default branch name\n" ++
    "hint: is subject to change. To configure the initial branch name to use in all\n" ++
    "hint: of your new repositories, which will suppress this warning, call:\n" ++
    "hint: \n" ++
    "hint: \tgit config --global init.defaultBranch <name>\n" ++
    "hint: \n" ++
    "hint: Names commonly chosen instead of 'master' are 'main', 'trunk' and\n" ++
    "hint: 'development'. The just-created branch can be renamed via this command:\n" ++
    "hint: \n" ++
    "hint: \tgit branch -m <name>\n";
