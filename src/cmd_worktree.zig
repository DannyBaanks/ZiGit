const std = @import("std");
const mem = std.mem;
const Dir = std.Io.Dir;
const Ctx = @import("main.zig").Ctx;
const ci = @import("cmd_index.zig");
const State = ci.State;
const index = @import("index.zig");
const ignore = @import("ignore.zig");
const Str = []const u8;
const Args = []const [:0]const u8;

fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return mem.startsWith(u8, a, b);
}

pub fn run(ctx: *Ctx, cmd: Str, args: Args) void {
    const code = execute(ctx, cmd, args) catch |err| switch (err) {
        error.Reported => ctx.exit(128),
        error.Usage => ctx.exit(129),
        error.Corrupt => ctx.die("index file corrupt", .{}),
        error.WriteIndex => ctx.die("Unable to write new index file", .{}),
        else => ctx.die("{s}: {t}", .{ cmd, err }),
    };
    ctx.exit(code);
}

const Options = struct {
    paths: std.ArrayList(Str) = .empty,
    quiet: bool = false,
    verbose: bool = false,
    nul: bool = false,
    stdin: bool = false,
    nonmatching: bool = false,
    no_index: bool = false,

    fn parse(s: *State, cmd: Str, args: Args) !Options {
        var o: Options = .{};
        var literal = false;
        for (args) |arg| {
            if (literal or arg.len < 2 or arg[0] != '-') {
                try o.paths.append(s.ctx.gpa, arg);
            } else if (eq(arg, "--")) {
                literal = true;
            } else if (eq(arg, "--quiet")) o.quiet = true else if (eq(arg, "--verbose")) o.verbose = true else if (eq(arg, "--stdin")) o.stdin = true else if (eq(arg, "--non-matching")) o.nonmatching = true else if (eq(arg, "--no-index")) o.no_index = true else {
                for (arg[1..]) |c| switch (c) {
                    'q' => o.quiet = true,
                    'v' => o.verbose = true,
                    'n' => o.nonmatching = true,
                    'z' => o.nul = true,
                    else => return s.usage(cmd),
                };
            }
        }
        return o;
    }
};

fn execute(ctx: *Ctx, cmd: Str, args: Args) !u8 {
    var repo = ctx.openRepo();
    const a = ctx.gpa;
    const cwd = try std.process.currentPathAlloc(ctx.io, a);
    const cfg = try @import("cmd_config.zig").effective(ctx, repo.path);
    const root = if (ctx.env.get("GIT_WORK_TREE")) |p| try std.fs.path.resolve(a, &.{ cwd, p }) else if (ci.enabled(cfg.get("core", "bare"), false)) return bare(ctx) else if (repo.gitfile_root) |r| r else if (eq(std.fs.path.basename(repo.path), ".git")) std.fs.path.dirname(repo.path).? else cwd;
    if (ctx.env.get("GIT_WORK_TREE") == null and (eq(cwd, repo.path) or (starts(cwd, repo.path) and cwd[repo.path.len] == '/'))) return bare(ctx);
    const prefix = if (cwd.len > root.len and starts(cwd, root) and cwd[root.len] == '/') try mem.concat(a, u8, &.{ cwd[root.len + 1 ..], "/" }) else "";
    var s: State = .{ .ctx = ctx, .repo = &repo, .cfg = cfg, .root = root, .prefix = prefix };
    const o = try Options.parse(&s, cmd, args);
    const file = if (ctx.env.get("GIT_INDEX_FILE")) |p| try std.fs.path.resolve(a, &.{ cwd, p }) else try std.fs.path.join(a, &.{ repo.path, "index" });
    if (!o.no_index) {
        const raw = Dir.cwd().readFileAlloc(ctx.io, file, a, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (raw) |data| s.idx = index.Index.decode(a, repo.algo, data, ctx.err) catch |err| switch (err) {
            error.ShortIndex => return s.fatal("{s}: index file smaller than expected", .{ctx.env.get("GIT_INDEX_FILE") orelse ".git/index"}),
            else => return err,
        };
    }
    return checkIgnore(&s, o);
}

fn bare(ctx: *Ctx) error{Reported} {
    ctx.err.writeAll("fatal: this operation must be run in a work tree\n") catch {};
    return error.Reported;
}

fn normalize(s: *State, arg: Str) !Str {
    if (arg.len == 0) return s.fatal("empty string is not a valid pathspec. please use . instead if you meant to match all paths", .{});
    const top = starts(arg, ":/") or starts(arg, ":(top)");
    const raw = if (starts(arg, ":/")) arg[2..] else if (starts(arg, ":(top)")) arg[6..] else if (starts(arg, ":")) arg[1..] else arg;
    var temp = s.*;
    if (top) temp.prefix = "";
    const resolved = try std.fs.path.resolve(s.ctx.gpa, &.{ s.root, temp.prefix, raw });
    if (!eq(resolved, s.root) and (!starts(resolved, s.root) or resolved[s.root.len] != '/'))
        return s.fatal("{s}: '{s}' is outside repository at '{s}'", .{ arg, arg, s.root });
    const path = try temp.normalize(raw);
    for (path, 0..) |c, i| {
        if (c != '/') continue;
        const parent = path[0..i];
        if (s.idx.find(parent)) |e| {
            if (e.stat.mode == 0o160000 and i + 1 < path.len) return s.fatal("Pathspec '{s}' is in submodule '{s}'", .{ arg, parent });
        }
        const st = Dir.cwd().statFile(s.ctx.io, try s.workPath(parent), .{ .follow_symlinks = false }) catch break;
        if (st.kind == .sym_link) return s.fatal("pathspec '{s}' is beyond a symbolic link", .{arg});
    }
    return path;
}

fn trackedBelow(s: *State, path: Str) !bool {
    const prefix = try mem.concat(s.ctx.gpa, u8, &.{ path, "/" });
    const n = s.idx.lower(prefix);
    return n < s.idx.entries.items.len and starts(s.idx.entries.items[n].path, prefix);
}

fn checkIgnore(s: *State, o: Options) !u8 {
    const args = o.paths.items;
    if (o.stdin and args.len != 0) return s.fatal("cannot specify pathnames with --stdin", .{});
    if (!o.stdin and o.nul) return s.fatal("-z only makes sense with --stdin", .{});
    if (!o.stdin and args.len == 0) return s.fatal("no path specified", .{});
    if (o.quiet and args.len > 1) return s.fatal("--quiet is only valid with a single pathname", .{});
    if (o.quiet and o.verbose) return s.fatal("cannot have both --quiet and --verbose", .{});
    if (o.nonmatching and !o.verbose) return s.fatal("--non-matching is only valid with --verbose", .{});
    var m = try ignore.Matcher.init(s);
    var found = false;
    if (o.stdin) {
        var buf: [65536]u8 = undefined;
        var input = std.Io.File.stdin().readerStreaming(s.ctx.io, &buf);
        while (try input.interface.takeDelimiter(if (o.nul) 0 else '\n')) |line| {
            const path = if (o.nul) line else ci.unquote(s.ctx.gpa, line) catch return s.fatal("line is badly quoted", .{});
            found = try checkOne(s, o, &m, path) or found;
            try s.ctx.out.flush();
        }
    } else {
        for (args) |arg| _ = try normalize(s, arg);
        for (args) |arg| found = try checkOne(s, o, &m, arg) or found;
    }
    return @intFromBool(!found);
}

fn checkOne(s: *State, o: Options, m: *ignore.Matcher, arg: Str) !bool {
    if (starts(arg, ":!") or starts(arg, ":^") or starts(arg, ":(exclude)"))
        return s.fatal("{s}: pathspec magic not supported by this command: 'exclude' (mnemonic: '!')", .{arg});
    if (starts(arg, ":(") and !starts(arg, ":(top)")) {
        const end = mem.indexOfAny(u8, arg[2..], ":,)") orelse arg.len - 2;
        return s.fatal("{s}: pathspec magic not supported by this command: '{s}'", .{ arg, arg[2..][0..end] });
    }
    const normalized = try normalize(s, arg);
    const path = mem.trimEnd(u8, normalized, "/");
    var rule: ?ignore.Rule = null;
    if (path.len != 0 and s.idx.find(path) == null and !try trackedBelow(s, path)) {
        const st = s.stat(path, null) catch null;
        rule = try m.match(path, normalized.len != path.len or (st != null and st.?.mode == 0o040000));
    }
    const found = rule != null and (o.verbose or !rule.?.negative);
    if (!o.quiet and (found or o.nonmatching)) {
        const w = s.ctx.out;
        const high = ci.enabled(s.cfg.get("core", "quotepath"), true);
        if (o.verbose) {
            if (rule) |r| {
                if (o.nul) try w.writeAll(r.source) else try ci.quoted(w, r.source, high);
                try w.print("{c}{d}{c}{s}{c}", .{ @as(u8, if (o.nul) 0 else ':'), r.number, @as(u8, if (o.nul) 0 else ':'), r.raw, @as(u8, if (o.nul) 0 else '\t') });
            } else try w.writeAll(if (o.nul) "\x00\x00\x00" else "::\t");
        }
        if (o.nul) try w.writeAll(arg) else try ci.quoted(w, arg, high);
        try w.writeByte(if (o.nul) 0 else '\n');
    }
    return found;
}
