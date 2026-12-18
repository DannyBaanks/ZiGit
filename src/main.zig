const std = @import("std");
const object = @import("object.zig");
const repo_mod = @import("repo.zig");
const tree = @import("tree.zig");
const commit = @import("commit.zig");
const config = @import("config.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Repo = repo_mod.Repo;
const Oid = object.Oid;

pub const version = "0.0.1";

// Handled OS errors (for example a denied DNS lookup during identity
// discovery) must not inject Zig debug backtraces into CLI diagnostics.
pub const std_options: std.Options = .{ .unexpected_error_tracing = false };

pub const Ctx = struct {
    io: Io,
    gpa: Allocator,
    env: *const std.process.Environ.Map,
    out: *Io.Writer,
    err: *Io.Writer,

    pub fn exit(ctx: *Ctx, code: u8) noreturn {
        ctx.out.flush() catch {};
        ctx.err.flush() catch {};
        std.process.exit(code);
    }

    pub fn die(ctx: *Ctx, comptime fmt: []const u8, args: anytype) noreturn {
        ctx.out.flush() catch {};
        ctx.err.print("fatal: " ++ fmt ++ "\n", args) catch {};
        ctx.exit(128);
    }

    pub fn usage(ctx: *Ctx, text: []const u8) noreturn {
        ctx.out.flush() catch {};
        ctx.err.print("usage: {s}\n", .{text}) catch {};
        ctx.exit(129);
    }

    pub fn openRepo(ctx: *Ctx) Repo {
        var failure: repo_mod.OpenFailure = .{};
        return repo_mod.open(ctx.io, ctx.gpa, ctx.env, &failure) catch |err| switch (err) {
            error.NotARepository => if (ctx.env.get("GIT_DIR")) |d| ctx.die("not a git repository: '{s}'", .{d}) else ctx.die("not a git repository (or any of the parent directories): .git", .{}),
            error.BadConfig => ctx.die("{s}", .{failure.detail}),
            error.UnsupportedVersion => ctx.die("unsupported repository format version", .{}),
            error.UnknownExtension => ctx.die("unknown repository extension found:\n\t{s}", .{failure.detail}),
            error.UnknownObjectFormat => ctx.die("invalid value for 'extensions.objectformat': '{s}'", .{failure.detail}),
            error.OutOfMemory => ctx.die("out of memory", .{}),
        };
    }

    pub fn readStdin(ctx: *Ctx) []u8 {
        var buf: [4096]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(ctx.io, &buf);
        return r.interface.allocRemaining(ctx.gpa, .unlimited) catch |e| ctx.die("could not read from stdin: {t}", .{e});
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    var out_buf: [8192]u8 = undefined;
    var out_w = Io.File.stdout().writerStreaming(io, &out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_w = Io.File.stderr().writerStreaming(io, &err_buf);
    var ctx: Ctx = .{ .io = io, .gpa = arena, .env = init.environ_map, .out = &out_w.interface, .err = &err_w.interface };

    const argv = try init.minimal.args.toSlice(arena);
    var cli = @import("cmd_cli.zig").Front{ .ctx = &ctx, .env = init.environ_map };
    var words = argv[1..];
    while (true) {
        const command = try cli.parse(words);
        if (try dispatch(ctx, command[0], command[1..])) ctx.exit(0);
        words = try cli.expand(command);
    }
}

fn dispatch(context: Ctx, cmd: [:0]const u8, args: []const [:0]const u8) !bool {
    var ctx = context;

    if (std.mem.eql(u8, cmd, "init") or std.mem.eql(u8, cmd, "init-db")) {
        @import("cmd_init.zig").run(&ctx, args);
    } else if (@import("cmd_tools.zig").handles(cmd)) {
        @import("cmd_tools.zig").run(&ctx, cmd, args);
    } else if (std.mem.eql(u8, cmd, "submodule") or std.mem.eql(u8, cmd, "submodule--helper")) {
        @import("cmd_sub.zig").run(&ctx, cmd, args);
    } else if (@import("cmd_patch.zig").handles(cmd)) {
        @import("cmd_patch.zig").run(&ctx, cmd, args);
    } else if (std.mem.eql(u8, cmd, "remote")) {
        @import("remote.zig").run(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "pull")) {
        @import("cli_pull.zig").run(&ctx, args);
    } else if (@import("cli_tracking.zig").handles(cmd, args)) {
        @import("cli_tracking.zig").run(&ctx, cmd, args);
    } else if (std.mem.eql(u8, cmd, "merge-ours")) {
        @import("cmd_merge2.zig").ours(&ctx) catch ctx.exit(2);
    } else if (std.mem.eql(u8, cmd, "range-diff")) {
        @import("cmd_merge2.zig").rangeDiff(&ctx, args) catch |e| ctx.die("range-diff: {t}", .{e});
    } else if (std.mem.eql(u8, cmd, "rerere")) {
        @import("cmd_merge2.zig").run(&ctx, args) catch |e| ctx.die("rerere: {t}", .{e});
    } else if (@import("cmd_merge.zig").handles(cmd, args)) {
        @import("cmd_merge.zig").run(&ctx, cmd, args);
    } else if (std.mem.eql(u8, cmd, "merge-file")) {
        @import("merge_file.zig").run(&ctx, args) catch |e| ctx.die("merge-file: {t}", .{e});
    } else if (std.mem.eql(u8, cmd, "merge-base")) {
        try @import("merge_base.zig").run(&ctx, args);
    } else if (@import("cmd_hist2.zig").handles(cmd)) {
        @import("cmd_hist2.zig").run(&ctx, cmd, args);
    } else if (std.mem.eql(u8, cmd, "show")) {
        @import("cmd_log.zig").show(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "shortlog") or std.mem.eql(u8, cmd, "tag") or std.mem.eql(u8, cmd, "describe") or std.mem.eql(u8, cmd, "name-rev")) {
        @import("cmd_history.zig").run(&ctx, cmd, args);
    } else if (std.mem.eql(u8, cmd, "log") or std.mem.eql(u8, cmd, "rev-list")) {
        @import("cmd_log.zig").run(&ctx, args, std.mem.eql(u8, cmd, "rev-list"));
    } else if (std.mem.eql(u8, cmd, "check-attr")) {
        @import("cmd_attr.zig").run(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "config")) {
        @import("cmd_config.zig").run(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "hash-object")) {
        @import("cmd_attr.zig").hashObject(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "ls-tree")) {
        try @import("cmd_plumbing.zig").lsTree(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "cat-file")) {
        if (@import("plumbing_batch.zig").handles(args)) {
            @import("plumbing_batch.zig").run(&ctx, args) catch |e| ctx.die("cat-file: {t}", .{e});
        } else cmdCatFile(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "mktree")) {
        cmdMktree(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "verify-commit") or std.mem.eql(u8, cmd, "verify-tag") or std.mem.eql(u8, cmd, "check-mailmap") or std.mem.eql(u8, cmd, "hook") or std.mem.eql(u8, cmd, "column") or std.mem.eql(u8, cmd, "request-pull") or std.mem.eql(u8, cmd, "merge-index") or std.mem.eql(u8, cmd, "merge-one-file") or std.mem.eql(u8, cmd, "mergetool") or std.mem.eql(u8, cmd, "difftool")) {
        @import("cmd_sign.zig").run(&ctx, cmd, args) catch |e| ctx.die("{s}: {t}", .{ cmd, e });
    } else if (std.mem.eql(u8, cmd, "commit")) {
        @import("cmd_commit.zig").run(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "commit-tree")) {
        cmdCommitTree(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "check-ref-format")) {
        try @import("cmd_refs.zig").check(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "update-ref")) {
        try @import("cmd_refs.zig").update(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "symbolic-ref")) {
        try @import("cmd_refs.zig").symbolic(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "show-ref")) {
        try @import("cmd_refs.zig").show(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "rev-parse")) {
        if (args.len > 0 and std.mem.eql(u8, args[0], "--parseopt")) try @import("rev_parseopt.zig").run(&ctx, args[1..]) else try @import("plumbing_rev.zig").run(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "for-each-ref")) {
        @import("plumbing_refs.zig").run(&ctx, args) catch |e| ctx.die("for-each-ref: {t}", .{e});
    } else if (std.mem.eql(u8, cmd, "grep")) {
        @import("grep.zig").run(&ctx, args);
    } else if (std.mem.eql(u8, cmd, "sparse-checkout") or std.mem.eql(u8, cmd, "worktree") or std.mem.eql(u8, cmd, "mv") or std.mem.eql(u8, cmd, "clean")) {
        @import("cmd_wt.zig").run(&ctx, cmd, args);
    } else if (std.mem.eql(u8, cmd, "branch") or std.mem.eql(u8, cmd, "checkout-index") or
        std.mem.eql(u8, cmd, "reset") or std.mem.eql(u8, cmd, "restore") or std.mem.eql(u8, cmd, "checkout") or std.mem.eql(u8, cmd, "switch") or
        (std.mem.eql(u8, cmd, "read-tree") and @import("cmd_checkout.zig").mergeArgs(args)))
    {
        @import("cmd_checkout.zig").run(&ctx, cmd, args);
    } else if (std.mem.eql(u8, cmd, "update-index") or std.mem.eql(u8, cmd, "ls-files") or
        std.mem.eql(u8, cmd, "write-tree") or std.mem.eql(u8, cmd, "read-tree"))
    {
        @import("cmd_index.zig").run(&ctx, cmd, args);
    } else if (std.mem.eql(u8, cmd, "check-ignore") or std.mem.eql(u8, cmd, "add") or std.mem.eql(u8, cmd, "rm") or std.mem.eql(u8, cmd, "status")) {
        @import("cmd_worktree.zig").run(&ctx, cmd, args);
    } else if (std.mem.eql(u8, cmd, "diff") or std.mem.eql(u8, cmd, "diff-tree") or
        std.mem.eql(u8, cmd, "diff-index") or std.mem.eql(u8, cmd, "diff-files"))
    {
        @import("cmd_diff.zig").run(&ctx, cmd, args);
    } else if (@import("cmd_instaweb.zig").handles(cmd)) {
        @import("cmd_instaweb.zig").run(&ctx, args);
    } else if (@import("remote_helper.zig").handles(cmd)) {
        @import("remote_helper.zig").run(&ctx, cmd, args);
    } else if (@import("cmd_wire.zig").handles(cmd)) {
        @import("cmd_wire.zig").run(&ctx, cmd, args) catch |e| ctx.die("{s}: {t}", .{ cmd, e });
    } else if (@import("cmd_net.zig").handles(cmd)) {
        @import("cmd_net.zig").run(&ctx, cmd, args) catch |e| ctx.die("{s}: {t}", .{ cmd, e });
    } else if (@import("cmd_transport.zig").handles(cmd)) {
        @import("cmd_transport.zig").run(&ctx, cmd, args);
    } else if (@import("cmd_export.zig").handles(cmd)) {
        @import("cmd_export.zig").run(&ctx, cmd, args);
    } else if (std.mem.eql(u8, cmd, "stage")) {
        @import("cmd_worktree.zig").run(&ctx, "add", args);
    } else if (std.mem.eql(u8, cmd, "fsck-objects")) {
        @import("cmd_maint.zig").run(&ctx, "fsck", args);
    } else if (std.mem.eql(u8, cmd, "pack-redundant") or std.mem.eql(u8, cmd, "maintenance") or std.mem.eql(u8, cmd, "multi-pack-index") or std.mem.eql(u8, cmd, "unpack-file") or std.mem.eql(u8, cmd, "for-each-repo")) {
        @import("cmd_perf.zig").run(&ctx, cmd, args);
    } else if (@import("cmd_maint.zig").handles(cmd)) {
        @import("cmd_maint.zig").run(&ctx, cmd, args);
    } else if (@import("cmd_pack.zig").handles(cmd)) {
        @import("cmd_pack.zig").run(&ctx, cmd, args);
    } else if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version")) {
        try ctx.out.print("zigit version {s}\n", .{version});
    } else {
        return false;
    }
    return true;
}

// ---------------------------------------------------------------- init

const description = "Unnamed repository; edit this file 'description' to name the repository.\n";

fn cmdInit(ctx: *Ctx, args: []const [:0]const u8) void {
    var quiet = false;
    var bare = false;
    var format: ?object.Algo = null;
    var branch: []const u8 = "master";
    var target: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-q") or std.mem.eql(u8, a, "--quiet")) {
            quiet = true;
        } else if (std.mem.eql(u8, a, "--bare")) {
            bare = true;
        } else if (std.mem.startsWith(u8, a, "--object-format=")) {
            format = parseFormat(ctx, a["--object-format=".len..]);
        } else if (std.mem.eql(u8, a, "--object-format")) {
            i += 1;
            if (i == args.len) ctx.usage("zigit init [--object-format=<format>]");
            format = parseFormat(ctx, args[i]);
        } else if (std.mem.startsWith(u8, a, "--initial-branch=")) {
            branch = a["--initial-branch=".len..];
        } else if (std.mem.eql(u8, a, "-b") or std.mem.eql(u8, a, "--initial-branch")) {
            i += 1;
            if (i == args.len) ctx.usage("zigit init [-b <branch-name>]");
            branch = args[i];
        } else if (a.len > 1 and a[0] == '-') {
            ctx.usage("zigit init [-q | --quiet] [--bare] [--object-format=<format>] [-b <branch-name>] [<directory>]");
        } else if (target == null) {
            target = a;
        } else {
            ctx.usage("zigit init [<directory>]");
        }
    }

    const io = ctx.io;
    const cwd = Io.Dir.cwd();
    if (target) |t| cwd.createDirPath(io, t) catch |e| ctx.die("cannot mkdir {s}: {t}", .{ t, e });
    const work = cwd.realPathFileAlloc(io, target orelse ".", ctx.gpa) catch |e| ctx.die("cannot resolve {s}: {t}", .{ target orelse ".", e });
    const git_path = if (bare) work else std.fs.path.join(ctx.gpa, &.{ work, ".git" }) catch ctx.die("out of memory", .{});
    cwd.createDirPath(io, git_path) catch |e| ctx.die("cannot mkdir {s}: {t}", .{ git_path, e });
    var gd = Io.Dir.openDirAbsolute(io, git_path, .{}) catch |e| ctx.die("cannot open {s}: {t}", .{ git_path, e });
    defer gd.close(io);

    const reinit = if (gd.access(io, "HEAD", .{})) true else |_| false;
    if (reinit) {
        if (format) |want| {
            var failure: repo_mod.OpenFailure = .{};
            var env = std.process.Environ.Map.init(ctx.gpa);
            env.put("GIT_DIR", git_path) catch ctx.die("out of memory", .{});
            var existing = repo_mod.open(io, ctx.gpa, &env, &failure) catch ctx.die("unable to read existing repository at {s}", .{git_path});
            defer existing.deinit();
            if (existing.algo != want) ctx.die("attempt to reinitialize repository with different hash", .{});
        }
    } else {
        const algo = format orelse .sha1;
        const dirs = [_][]const u8{ "branches", "hooks", "info", "objects/info", "objects/pack", "refs/heads", "refs/tags" };
        for (dirs) |d| gd.createDirPath(io, d) catch |e| ctx.die("cannot mkdir {s}: {t}", .{ d, e });

        var head_buf: [512]u8 = undefined;
        const head = std.fmt.bufPrint(&head_buf, "ref: refs/heads/{s}\n", .{branch}) catch ctx.die("invalid initial branch name: '{s}'", .{branch});
        var cfg: Io.Writer.Allocating = .init(ctx.gpa);
        const w = &cfg.writer;
        w.print("[core]\n\trepositoryformatversion = {d}\n\tfilemode = true\n\tbare = {}\n", .{ @intFromBool(algo == .sha256), bare }) catch ctx.die("out of memory", .{});
        if (!bare) w.writeAll("\tlogallrefupdates = true\n") catch ctx.die("out of memory", .{});
        if (algo == .sha256) w.writeAll("[extensions]\n\tobjectformat = sha256\n") catch ctx.die("out of memory", .{});

        writeNew(ctx, gd, "description", description);
        writeNew(ctx, gd, "config", cfg.written());
        writeNew(ctx, gd, "HEAD", head);
    }

    if (!quiet) {
        const verb = if (reinit) "Reinitialized existing" else "Initialized empty";
        ctx.out.print("{s} Git repository in {s}/\n", .{ verb, git_path }) catch {};
    }
}

fn parseFormat(ctx: *Ctx, name: []const u8) object.Algo {
    return std.meta.stringToEnum(object.Algo, name) orelse ctx.die("unknown hash algorithm '{s}'", .{name});
}

fn writeNew(ctx: *Ctx, dir: Io.Dir, name: []const u8, data: []const u8) void {
    var af = dir.createFileAtomic(ctx.io, name, .{ .replace = true }) catch |e| ctx.die("cannot create {s}: {t}", .{ name, e });
    defer af.deinit(ctx.io);
    var w = af.file.writer(ctx.io, &.{});
    w.interface.writeAll(data) catch |e| ctx.die("cannot write {s}: {t}", .{ name, e });
    af.replace(ctx.io) catch |e| ctx.die("cannot write {s}: {t}", .{ name, e });
}

// ---------------------------------------------------------------- hash-object

pub fn cmdHashObject(ctx: *Ctx, args: []const [:0]const u8) void {
    var type_name: []const u8 = "blob";
    var write = false;
    var from_stdin = false;
    var literally = false;
    var files: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-w")) {
            write = true;
        } else if (std.mem.eql(u8, a, "--stdin")) {
            if (from_stdin) {
                ctx.err.print("error: Multiple --stdin arguments are not supported\n", .{}) catch {};
                ctx.usage("zigit hash-object [-t <type>] [-w] [--stdin] [--] <file>...");
            }
            from_stdin = true;
        } else if (std.mem.eql(u8, a, "--literally")) {
            literally = true;
        } else if (std.mem.eql(u8, a, "-t")) {
            i += 1;
            if (i == args.len) ctx.usage("zigit hash-object [-t <type>] [-w] [--stdin] <file>...");
            type_name = args[i];
        } else if (std.mem.eql(u8, a, "--")) {
            for (args[i + 1 ..]) |f| files.append(ctx.gpa, f) catch ctx.die("out of memory", .{});
            break;
        } else if (a.len > 1 and a[0] == '-') {
            ctx.usage("zigit hash-object [-t <type>] [-w] [--stdin] [--literally] [--] <file>...");
        } else {
            files.append(ctx.gpa, a) catch ctx.die("out of memory", .{});
        }
    }

    // --literally may follow -t and permits arbitrary type names.
    const kind = object.Kind.parse(type_name);
    if (!literally and kind == null) ctx.die("invalid object type \"{s}\"", .{type_name});
    var repo: ?Repo = if (write) ctx.openRepo() else blk: {
        var failure: repo_mod.OpenFailure = .{};
        break :blk repo_mod.open(ctx.io, ctx.gpa, ctx.env, &failure) catch null;
    };
    const algo: object.Algo = if (repo) |r| r.algo else .sha1;

    const dest = if (write) &repo.? else null;
    const check = if (literally) null else kind;
    if (from_stdin) hashOne(ctx, dest, algo, type_name, check, ctx.readStdin());
    for (files.items) |f| {
        const data = Io.Dir.cwd().readFileAlloc(ctx.io, f, ctx.gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => ctx.die("could not open '{s}' for reading: No such file or directory", .{f}),
            else => ctx.die("could not open '{s}' for reading: {t}", .{ f, e }),
        };
        hashOne(ctx, dest, algo, type_name, check, data);
    }
}

pub fn hashOne(ctx: *Ctx, dest: ?*Repo, algo: object.Algo, type_name: []const u8, check: ?object.Kind, data: []const u8) void {
    var buf: [object.max_header_len]u8 = undefined;
    const hdr = if (check) |kind| blk: {
        checkFormat(ctx, algo, kind, data);
        break :blk object.header(&buf, kind, data.len);
    } else std.fmt.allocPrint(ctx.gpa, "{s} {d}\x00", .{ type_name, data.len }) catch ctx.die("out of memory", .{});
    const oid = if (dest) |repo|
        repo.writeWithHeader(hdr, data) catch |e| ctx.die("unable to write object: {t}", .{e})
    else
        object.hashWithHeader(algo, hdr, data);
    var hex: [64]u8 = undefined;
    ctx.out.print("{s}\n", .{oid.hex(&hex)}) catch {};
}

fn checkFormat(ctx: *Ctx, algo: object.Algo, kind: object.Kind, data: []const u8) void {
    const ok = switch (kind) {
        .blob => true,
        .tree => if (tree.validate(algo, data)) true else |err| rejectTree(ctx, err),
        .commit => if (commit.validateCommit(algo, data)) true else |_| false,
        .tag => if (commit.validateTag(algo, data)) true else |_| false,
    };
    if (!ok) {
        ctx.err.print("error: object fails fsck: malformed {t}\n", .{kind}) catch {};
        ctx.die("refusing to create malformed object", .{});
    }
}

fn rejectTree(ctx: *Ctx, err: tree.ParseError) noreturn {
    const bad_tree = "\nerror: object fails fsck: badTree: cannot be parsed as a tree";
    const message = switch (err) {
        error.ShortTree => "too-short tree object" ++ bad_tree,
        error.BadMode => "malformed mode in tree entry" ++ bad_tree,
        error.EmptyName => "empty filename in tree entry" ++ bad_tree,
        error.DuplicateEntries => "object fails fsck: duplicateEntries: contains duplicate file entries",
        error.MalformedTree => "object fails fsck: malformed tree",
    };
    ctx.err.print("error: {s}\n", .{message}) catch {};
    ctx.die("refusing to create malformed object", .{});
}

// ---------------------------------------------------------------- cat-file

const cat_usage = "zigit cat-file <type> <object>\n   or: zigit cat-file (-e | -p | -t | -s) <object>";

fn isCatMode(arg: []const u8) bool {
    return arg.len == 2 and arg[0] == '-' and std.mem.indexOfScalar(u8, "epst", arg[1]) != null;
}

fn cmdCatFile(ctx: *Ctx, args: []const [:0]const u8) void {
    if (args.len >= 2 and isCatMode(args[0])) {
        if (isCatMode(args[1]) and args[0][1] != args[1][1]) {
            ctx.err.print("error: {s} is incompatible with {s}\n", .{ args[1], args[0] }) catch {};
            ctx.exit(129);
        }
        if (args.len > 2) ctx.err.print("fatal: too many arguments\n\n", .{}) catch {};
    }
    if (args.len != 2) {
        if (args.len == 1 and args[0].len == 2 and args[0][0] == '-')
            ctx.err.print("fatal: <object> required with '{s}'\n\n", .{args[0]}) catch {};
        ctx.usage(cat_usage);
    }
    const opt = args[0];
    const name = args[1];
    var repo = ctx.openRepo();
    defer repo.deinit();

    if (opt.len == 2 and opt[0] == '-') {
        if (!isCatMode(opt)) ctx.usage(cat_usage);
    } else if (object.Kind.parse(opt) == null) {
        ctx.die("invalid object type \"{s}\"", .{opt});
    }

    const oid = @import("refs.zig").resolve(&repo, name, ctx.err) catch |e| switch (e) {
        error.Ambiguous => {
            ctx.err.print("error: short object ID {s} is ambiguous\n", .{name}) catch {};
            ctx.die("Not a valid object name {s}", .{name});
        },
        else => ctx.die("Not a valid object name {s}", .{name}),
    };

    // Existence does not require a parseable header.
    if (std.mem.eql(u8, opt, "-e")) {
        if (!repo.hasObject(&oid)) ctx.exit(1);
        return;
    }
    // -t and -s only inflate the header: corruption past it goes unseen.
    if (opt[0] == '-' and opt[1] != 'p') {
        const hdr = repo.readHeader(&oid) catch |e| readFailed(ctx, &repo, &oid, name, opt, e);
        switch (opt[1]) {
            't' => ctx.out.print("{t}\n", .{hdr.kind}) catch {},
            's' => ctx.out.print("{d}\n", .{hdr.size}) catch {},
            else => unreachable,
        }
        return;
    }

    const obj = repo.readObject(&oid) catch |e| readFailed(ctx, &repo, &oid, name, opt, e);
    if (opt[0] != '-') {
        const want = object.Kind.parse(opt).?;
        const peeled = peel(ctx, &repo, obj, want) orelse ctx.die("git cat-file {s}: bad file", .{name});
        ctx.out.writeAll(peeled.data) catch {};
        return;
    }
    switch (obj.kind) {
        .tree => tree.print(ctx.out, repo.algo, obj.data) catch |e| ctx.die("corrupt tree {s}: {t}", .{ name, e }),
        else => ctx.out.writeAll(obj.data) catch {},
    }
}

fn readFailed(ctx: *Ctx, repo: *const Repo, oid: *const Oid, name: []const u8, opt: []const u8, e: Repo.ReadError) noreturn {
    var hex: [64]u8 = undefined;
    switch (e) {
        error.UnknownType => ctx.die("invalid object type", .{}),
        error.HeaderTooLong => {
            ctx.err.print("error: header for {s} too long, exceeds {d} bytes\n", .{ oid.hex(&hex), object.max_header_len }) catch {};
            if (std.mem.eql(u8, opt, "-p")) ctx.die("Not a valid object name {s}", .{name});
            ctx.die("git cat-file: could not get object info", .{});
        },
        error.MissingObject => {
            if (opt[0] != '-') ctx.die("git cat-file {s}: bad file", .{name});
            switch (opt[1]) {
                'p' => ctx.die("Not a valid object name {s}", .{name}),
                else => ctx.die("git cat-file: could not get object info", .{}),
            }
        },
        error.HashMismatch => ctx.die("hash mismatch {s}", .{oid.hex(&hex)}),
        error.TrailingGarbage => {
            const h = oid.hex(&hex);
            ctx.err.print("error: garbage at end of loose object '{s}'\n", .{h}) catch {};
            ctx.die("loose object {s} (stored in {s}/objects/{s}/{s}) is corrupt", .{ h, repo.path, h[0..2], h[2..] });
        },
        else => {
            ctx.err.print("error: unable to unpack {s} header: {t}\n", .{ oid.hex(&hex), e }) catch {};
            ctx.die("git cat-file: could not get object info", .{});
        },
    }
}

/// Follows tag -> object and commit -> tree until `want` is reached.
fn peel(ctx: *Ctx, repo: *Repo, start: object.Object, want: object.Kind) ?object.Object {
    var obj = start;
    var depth: usize = 0;
    while (obj.kind != want) : (depth += 1) {
        if (depth > 64) return null;
        const key: []const u8 = switch (obj.kind) {
            .tag => "object ",
            .commit => if (want == .tree) "tree " else return null,
            else => return null,
        };
        if (!std.mem.startsWith(u8, obj.data, key)) return null;
        const hex = obj.data[key.len..][0..@min(obj.data.len - key.len, repo.algo.hexLen())];
        const next = Oid.parseHex(repo.algo, hex) catch return null;
        obj = repo.readObject(&next) catch |e| ctx.die("unable to read {s}: {t}", .{ hex, e });
    }
    return obj;
}

// ---------------------------------------------------------------- mktree

fn cmdMktree(ctx: *Ctx, args: []const [:0]const u8) void {
    var allow_missing = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--missing")) allow_missing = true else ctx.usage("zigit mktree [--missing]");
    }
    var repo = ctx.openRepo();
    defer repo.deinit();

    var entries: std.ArrayList(tree.Entry) = .empty;
    var lines = std.mem.splitScalar(u8, ctx.readStdin(), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse ctx.die("input format error: {s}", .{line});
        var fields = std.mem.splitScalar(u8, line[0..tab], ' ');
        const mode_s = fields.next() orelse ctx.die("input format error: {s}", .{line});
        const kind_s = fields.next() orelse ctx.die("input format error: {s}", .{line});
        const oid_s = fields.next() orelse ctx.die("input format error: {s}", .{line});
        if (fields.next() != null) ctx.die("input format error: {s}", .{line});
        const path = line[tab + 1 ..];
        if (std.mem.indexOfScalar(u8, path, '/') != null) ctx.die("path {s} contains slash", .{path});

        const mode = std.fmt.parseInt(u32, mode_s, 8) catch ctx.die("input format error: {s}", .{line});
        const oid = Oid.parseHex(repo.algo, oid_s) catch ctx.die("input format error: {s}", .{line});
        const e: tree.Entry = .{ .mode = mode, .name = path, .oid = oid };
        const mode_kind = e.kindName();
        const kind = object.Kind.parse(kind_s) orelse ctx.die("invalid object type \"{s}\"", .{kind_s});
        if (!std.mem.eql(u8, mode_kind, @tagName(kind)))
            ctx.die("object type ({s}) doesn't match mode type ({s})", .{ kind_s, mode_kind });

        if (kind != .commit and !allow_missing) {
            const obj = repo.readObject(&oid) catch ctx.die("entry '{s}' object {s} is unavailable", .{ path, oid_s });
            if (obj.kind != kind)
                ctx.die("entry '{s}' object {s} is a {t} but specified type was ({s})", .{ path, oid_s, obj.kind, kind_s });
        }
        entries.append(ctx.gpa, e) catch ctx.die("out of memory", .{});
    }

    const data = tree.build(ctx.gpa, entries.items) catch ctx.die("out of memory", .{});
    const oid = repo.writeObject(.tree, data) catch |e| ctx.die("unable to write tree: {t}", .{e});
    var hex: [64]u8 = undefined;
    ctx.out.print("{s}\n", .{oid.hex(&hex)}) catch {};
}

// ---------------------------------------------------------------- commit-tree

fn cmdCommitTree(ctx: *Ctx, args: []const [:0]const u8) void {
    var repo = ctx.openRepo();
    defer repo.deinit();

    var tree_name: ?[]const u8 = null;
    var parents: std.ArrayList(Oid) = .empty;
    var message: std.ArrayList(u8) = .empty;
    var have_message = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-p") or std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "-F")) {
            i += 1;
            if (i == args.len) ctx.die("option '{s}' requires a value", .{a});
            const v = args[i];
            switch (a[1]) {
                'p' => {
                    const p = resolveKind(ctx, &repo, v, .commit);
                    const dup = for (parents.items) |q| {
                        if (q.eql(p)) break true;
                    } else false;
                    if (dup) {
                        ctx.err.print("error: duplicate parent {s} ignored\n", .{v}) catch {};
                    } else parents.append(ctx.gpa, p) catch ctx.die("out of memory", .{});
                },
                'm' => {
                    if (message.items.len > 0) message.append(ctx.gpa, '\n') catch ctx.die("out of memory", .{});
                    message.appendSlice(ctx.gpa, v) catch ctx.die("out of memory", .{});
                    completeLine(ctx, &message);
                    have_message = true;
                },
                'F' => {
                    if (message.items.len > 0) message.append(ctx.gpa, '\n') catch ctx.die("out of memory", .{});
                    const text = if (std.mem.eql(u8, v, "-")) ctx.readStdin() else Io.Dir.cwd().readFileAlloc(ctx.io, v, ctx.gpa, .unlimited) catch |e| ctx.die("could not read log file '{s}': {t}", .{ v, e });
                    message.appendSlice(ctx.gpa, text) catch ctx.die("out of memory", .{});
                    have_message = true;
                },
                else => unreachable,
            }
        } else if (a.len > 1 and a[0] == '-') {
            ctx.usage("zigit commit-tree <tree> [(-p <parent>)...] [(-m <message>)...] [(-F <file>)...]");
        } else if (tree_name == null) {
            tree_name = a;
        } else {
            ctx.usage("zigit commit-tree <tree> [(-p <parent>)...]");
        }
    }
    const tree_oid = resolveKind(ctx, &repo, tree_name orelse ctx.usage("zigit commit-tree <tree> [(-p <parent>)...]"), .tree);
    if (!have_message) message.appendSlice(ctx.gpa, ctx.readStdin()) catch ctx.die("out of memory", .{});

    var cfg_text: []const u8 = "";
    if (repo.dir.readFileAlloc(ctx.io, "config", ctx.gpa, .limited(1 << 20))) |t| cfg_text = t else |_| {}
    var cfg = config.parse(ctx.gpa, cfg_text) catch ctx.die("out of memory", .{});
    var author_buf: [64]u8 = undefined;
    var committer_buf: [64]u8 = undefined;
    const author = ident(ctx, &cfg, "AUTHOR", &author_buf);
    const committer = ident(ctx, &cfg, "COMMITTER", &committer_buf);

    const data = commit.build(ctx.gpa, tree_oid, parents.items, author, committer, message.items) catch ctx.die("out of memory", .{});
    const oid = repo.writeObject(.commit, data) catch |e| ctx.die("unable to write commit: {t}", .{e});
    var hex: [64]u8 = undefined;
    ctx.out.print("{s}\n", .{oid.hex(&hex)}) catch {};
}

fn completeLine(ctx: *Ctx, buf: *std.ArrayList(u8)) void {
    if (buf.items.len > 0 and buf.items[buf.items.len - 1] != '\n') buf.append(ctx.gpa, '\n') catch ctx.die("out of memory", .{});
}

/// commit-tree takes its tree and parents as they are: no peeling, as in git.
fn resolveKind(ctx: *Ctx, repo: *Repo, name: []const u8, want: object.Kind) Oid {
    const oid = @import("refs.zig").resolve(repo, name, ctx.err) catch ctx.die("not a valid object name {s}", .{name});
    var hex: [64]u8 = undefined;
    const obj = repo.readObject(&oid) catch ctx.die("{s} is not a valid '{t}' object", .{ oid.hex(&hex), want });
    if (obj.kind != want) ctx.die("{s} is not a valid '{t}' object", .{ oid.hex(&hex), want });
    return oid;
}

fn ident(ctx: *Ctx, cfg: *const config.Config, comptime who: []const u8, date_buf: []u8) commit.Ident {
    const name = ctx.env.get("GIT_" ++ who ++ "_NAME") orelse cfg.get("user", "name") orelse
        ctx.die("unable to auto-detect name (set GIT_" ++ who ++ "_NAME or user.name)", .{});
    const email = ctx.env.get("GIT_" ++ who ++ "_EMAIL") orelse cfg.get("user", "email") orelse
        ctx.die("unable to auto-detect email address (set GIT_" ++ who ++ "_EMAIL or user.email)", .{});
    const date = if (ctx.env.get("GIT_" ++ who ++ "_DATE")) |d|
        commit.parseRawDate(d, date_buf) catch ctx.die("invalid date format: {s}", .{d})
    else blk: {
        const now = Io.Clock.now(.real, ctx.io);
        const secs = @divFloor(now.nanoseconds, std.time.ns_per_s);
        break :blk std.fmt.bufPrint(date_buf, "{d} +0000", .{secs}) catch unreachable;
    };
    const clean_name = commit.trimCrud(name);
    if (clean_name.len == 0) ctx.die("empty ident name (for <{s}>) not allowed", .{email});
    return .{ .name = clean_name, .email = commit.trimCrud(email), .date = date };
}

test {
    _ = object;
    _ = repo_mod;
    _ = tree;
    _ = commit;
    _ = config;
    _ = @import("fuzz.zig");
}
