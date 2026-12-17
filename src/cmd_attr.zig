const std = @import("std");
const attr = @import("attr.zig");
const ci = @import("cmd_index.zig");
const State = ci.State;
const main = @import("main.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = @import("worktree.zig").eq;
const starts = @import("worktree.zig").starts;

pub fn run(ctx: *main.Ctx, args: Args) void {
    checkAttr(ctx, args) catch |err| switch (err) {
        error.Reported => ctx.exit(128),
        error.Usage => ctx.usage("git check-attr [--source <tree-ish>] [-a | --all | <attr>...] [--] <pathname>..."),
        else => ctx.die("check-attr: {t}", .{err}),
    };
}

fn state(ctx: *main.Ctx, r: *@import("repo.zig").Repo) !State {
    const a = ctx.gpa;
    var s = try ci.initState(ctx, r, try std.process.currentPathAlloc(ctx.io, a));
    s.cfg = try @import("cmd_config.zig").effective(ctx, attr.commonPath(r));
    const file = ctx.env.get("GIT_INDEX_FILE") orelse try std.fs.path.join(a, &.{ r.path, "index" });
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, file, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return s,
        else => return err,
    };
    s.idx = try @import("index.zig").Index.decode(a, r.algo, data, ctx.err);
    return s;
}

fn checkAttr(ctx: *main.Ctx, args: Args) !void {
    var all = false;
    var stdin = false;
    var nul = false;
    var cached = false;
    var source: ?Str = null;
    var split: ?usize = null;
    var words: std.ArrayList(Str) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (split != null or !starts(arg, "-")) {
            try words.append(ctx.gpa, arg);
        } else if (eq(arg, "--")) {
            split = words.items.len;
        } else if (eq(arg, "--all") or eq(arg, "-a")) {
            all = true;
        } else if (eq(arg, "--stdin")) {
            stdin = true;
        } else if (eq(arg, "--cached")) {
            cached = true;
        } else if (eq(arg, "-z")) {
            nul = true;
        } else if (eq(arg, "-az") or eq(arg, "-za")) {
            nul = true;
            all = true;
        } else if (starts(arg, "--source=")) {
            source = arg[9..];
        } else if (eq(arg, "--source")) {
            i += 1;
            if (i == args.len) return error.Usage;
            source = args[i];
        } else return error.Usage;
    }
    const count = split orelse if (all) 0 else if (stdin) words.items.len else @min(1, words.items.len);
    if ((count == 0) != all or (words.items.len == count) != stdin) return error.Usage;
    const names = words.items[0..count];
    for (names) |name| if (!attr.valid(name)) {
        try ctx.err.print("error: {s}: not a valid attribute name\n", .{name});
        ctx.exit(255);
    };
    var r = ctx.openRepo();
    var s = try state(ctx, &r);
    s.attrs = try attr.Store.init(&s, if (cached) .cached else .normal, source);
    if (stdin) {
        var buf: [65536]u8 = undefined;
        var input = std.Io.File.stdin().readerStreaming(ctx.io, &buf);
        while (try input.interface.takeDelimiter(if (nul) 0 else '\n')) |line| {
            const path = if (nul) line else ci.unquote(ctx.gpa, line) catch return s.fatal("line is badly quoted", .{});
            try show(&s, path, names, nul);
            try ctx.out.flush();
        }
    } else for (words.items[count..]) |path| try show(&s, path, names, nul);
}

fn show(s: *State, path: Str, names: []const Str, nul: bool) !void {
    const attrs = try attr.lookup(s, try s.normalize(path));
    const w = s.ctx.out;
    for (if (names.len == 0) attrs.names.keys() else names) |name| {
        const v = attrs.get(name);
        if (names.len == 0 and v == .unspecified) continue;
        if (nul) {
            try w.print("{s}\x00{s}\x00{s}\x00", .{ path, name, v.string() });
        } else {
            try ci.quoted(w, path, ci.enabled(s.cfg.get("core", "quotepath"), true));
            try w.print(": {s}: {s}\n", .{ name, v.string() });
        }
    }
}

const repo_mod = @import("repo.zig");
const object = @import("object.zig");
const convert = @import("convert.zig");

pub fn hashObject(ctx: *main.Ctx, args: Args) void {
    hashPaths(ctx, args) catch |err| switch (err) {
        error.Reported => ctx.exit(128),
        error.Usage => ctx.usage("git hash-object [-t <type>] [-w] [--path=<file> | --no-filters] [--stdin | --stdin-paths] [--] <file>..."),
        else => ctx.die("hash-object: {t}", .{err}),
    };
}

fn hashPaths(ctx: *main.Ctx, args: Args) !void {
    var override: ?Str = null;
    var paths = false;
    var disable = false;
    var write = false;
    var stdin = false;
    var literal = false;
    var kind: Str = "blob";
    var files: std.ArrayList(Str) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--")) {
            for (args[i + 1 ..]) |f| try files.append(ctx.gpa, f);
            break;
        } else if (eq(arg, "--stdin-paths")) {
            paths = true;
        } else if (eq(arg, "--no-filters")) {
            disable = true;
        } else if (eq(arg, "--path") or eq(arg, "-t")) {
            i += 1;
            if (i == args.len) return error.Usage;
            if (eq(arg, "-t")) kind = args[i] else override = args[i];
        } else if (starts(arg, "--path=")) {
            override = arg[7..];
        } else if (eq(arg, "-w")) {
            write = true;
        } else if (eq(arg, "--stdin")) {
            if (stdin) return error.Usage;
            stdin = true;
        } else if (eq(arg, "--literally")) {
            literal = true;
        } else if (arg.len > 1 and arg[0] == '-') return error.Usage else try files.append(ctx.gpa, arg);
    }
    if (!paths and !disable and override == null and (files.items.len == 0 or !eq(kind, "blob") or literal)) return main.cmdHashObject(ctx, args);
    if ((paths and (stdin or files.items.len != 0 or override != null)) or (disable and override != null)) return error.Usage;
    const check = if (literal) null else object.Kind.parse(kind) orelse ctx.die("invalid object type \"{s}\"", .{kind});
    var failure: repo_mod.OpenFailure = .{};
    var r: ?repo_mod.Repo = if (write) ctx.openRepo() else repo_mod.open(ctx.io, ctx.gpa, ctx.env, &failure) catch null;
    const algo: object.Algo = if (r) |repo| repo.algo else .sha1;
    const dest = if (write) &r.? else null;
    var s: ?State = if (r != null and !disable and check == .blob) try state(ctx, &r.?) else null;
    if (paths) {
        var lines = std.mem.splitScalar(u8, ctx.readStdin(), '\n');
        while (lines.next()) |line| {
            if (line.len == 0 and lines.peek() == null) break;
            try files.append(ctx.gpa, ci.unquote(ctx.gpa, line) catch ctx.die("line is badly quoted", .{}));
        }
    }
    for (0..files.items.len + @as(usize, @intFromBool(stdin))) |n| {
        const file: ?Str = if (stdin and n == 0) null else files.items[n - @intFromBool(stdin)];
        var data: Str = if (file) |f| std.Io.Dir.cwd().readFileAlloc(ctx.io, f, ctx.gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => ctx.die("could not open '{s}' for reading: No such file or directory", .{f}),
            else => ctx.die("could not open '{s}' for reading: {t}", .{ f, e }),
        } else ctx.readStdin();
        if (s) |*work| {
            if (override orelse file) |name| {
                const abs = try std.fs.path.resolve(ctx.gpa, &.{ work.root, work.prefix, name });
                const inside = starts(abs, work.root) and abs.len > work.root.len and abs[work.root.len] == '/';
                const path = if (inside) abs[work.root.len + 1 ..] else std.fs.path.basename(abs);
                data = try convert.clean(work, path, 0o100644, data, if (write) .write else .inspect);
            }
        }
        main.hashOne(ctx, dest, algo, kind, check, data);
    }
}
