const std = @import("std");
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const repo = @import("repo.zig");
const refs = @import("refs.zig");
const old = @import("cmd_refs.zig");
const hist = @import("history.zig");
const eq = hist.eq;
const starts = hist.starts;
const Str = []const u8;
const Args = []const [:0]const u8;

pub fn exclude(ctx: *Ctx, opt: Str) !void {
    var r = ctx.openRepo();
    defer r.deinit();
    var s = refs.Store{ .repo = &r };
    const prefix = if (opt.len > 18) opt[19..] else "";
    var names: std.StringHashMapUnmanaged(void) = .empty;
    for (try s.list()) |ref| try names.put(ctx.gpa, ref.name, {});
    var lines = mem.splitScalar(u8, ctx.readStdin(), '\n');
    while (lines.next()) |raw| {
        if (raw.len == 0 and lines.index == null) break;
        const line = if (mem.endsWith(u8, raw, "^{}")) raw[0 .. raw.len - 3] else raw;
        const name = if (mem.lastIndexOfAny(u8, line, " \t")) |i| line[i + 1 ..] else line;
        if (!starts(name, prefix)) continue;
        if (!refs.valid(name, false, false)) {
            try ctx.err.print("warning: ref '{s}' ignored\n", .{name});
        } else if (!names.contains(name)) try ctx.out.print("{s}\n", .{line});
    }
}

const env_names =
    \\GIT_ALTERNATE_OBJECT_DIRECTORIES
    \\GIT_CONFIG
    \\GIT_CONFIG_PARAMETERS
    \\GIT_CONFIG_COUNT
    \\GIT_OBJECT_DIRECTORY
    \\GIT_DIR
    \\GIT_WORK_TREE
    \\GIT_IMPLICIT_WORK_TREE
    \\GIT_GRAFT_FILE
    \\GIT_INDEX_FILE
    \\GIT_NO_REPLACE_OBJECTS
    \\GIT_REPLACE_REF_BASE
    \\GIT_PREFIX
    \\GIT_SHALLOW_FILE
    \\GIT_COMMON_DIR
    \\
;

pub fn shell(w: *std.Io.Writer, value: Str, bang: bool) !void {
    try w.writeByte('\'');
    for (value) |c| {
        if (c == '\'' or (bang and c == '!')) try w.print("'\\{c}'", .{c}) else try w.writeByte(c);
    }
    try w.writeByte('\'');
}

fn resolveDir(ctx: *Ctx, path: Str) !void {
    const cwd = try std.process.currentPathAlloc(ctx.io, ctx.gpa);
    const base = try std.fs.path.resolve(ctx.gpa, &.{ cwd, std.fs.path.dirname(path) orelse "." });
    if (try repo.readGitfile(ctx.io, ctx.gpa, base, path)) |dir| return ctx.out.print("{s}\n", .{dir});
    const abs = try std.fs.path.resolve(ctx.gpa, &.{ cwd, path });
    const found = repo.discover(ctx.io, ctx.gpa, abs, ctx.env.get("GIT_CEILING_DIRECTORIES")) catch "";
    if (!eq(abs, found)) ctx.die("not a gitdir '{s}'", .{path});
    try ctx.out.print("{s}\n", .{path});
}

fn superproject(ctx: *Ctx, r: *repo.Repo) !void {
    const root = r.gitfile_root orelse return;
    const parent = std.fs.path.dirname(root) orelse return;
    const dir = repo.discover(ctx.io, ctx.gpa, parent, ctx.env.get("GIT_CEILING_DIRECTORIES")) catch return;
    const top = std.fs.path.dirname(dir) orelse return;
    if (!starts(root, top) or root.len <= top.len) return;
    const file = try std.fs.path.join(ctx.gpa, &.{ dir, "index" });
    const bytes = std.Io.Dir.cwd().readFileAlloc(ctx.io, file, ctx.gpa, .unlimited) catch return;
    const idx = try @import("index.zig").Index.decode(ctx.gpa, r.algo, bytes, ctx.err);
    for (idx.entries.items) |entry| if (entry.stat.mode == 0o160000 and eq(entry.path, root[top.len + 1 ..])) return ctx.out.print("{s}\n", .{top});
}

fn any(key: Str, items: []const Str) bool {
    for (items) |v| if (eq(key, v)) return true;
    return false;
}

fn extended(args: Args) bool {
    for (args) |v| if (any(mem.sliceTo(v, '='), &.{
        "--show-cdup",
        "--git-common-dir",
        "--path-format",
        "--show-object-format",
        "--is-shallow-repository",
        "--show-superproject-working-tree",
        "--bisect",
        "--since",
        "--until",
        "--after",
        "--before",
        "--sq",
        "--default",
        "--revs-only",
        "--no-revs",
        "--flags",
        "--no-flags",
        "--disambiguate",
        "--",
    })) return true;
    return false;
}

const Output = struct {
    ctx: *Ctx,
    store: *refs.Store,
    sq: bool = false,
    revs: bool = true,
    other: bool = true,
    flags: bool = true,
    args: bool = true,
    symbolic: bool = false,
    full: bool = false,
    abbrev: bool = false,
    width: usize = 64,
    default: ?Str = null,
    count: usize = 0,

    fn emit(o: *Output, text: Str) !void {
        if (o.sq) {
            try shell(o.ctx.out, text, false);
            try o.ctx.out.writeByte(' ');
        } else try o.ctx.out.print("{s}\n", .{text});
    }
    fn tip(o: *Output, t: hist.Tip) !void {
        o.default = null;
        o.count += 1;
        if (!o.revs) return;
        var buf: [64]u8 = undefined;
        const value = if (o.full) blk: {
            const m = o.store.lookup(t.name) orelse return;
            break :blk if (o.abbrev) o.store.shorten(m.name) else m.name;
        } else if (o.symbolic) t.name else refs.abbrev(o.store.repo, t.id, o.width, &buf);
        if (t.negative) try o.ctx.out.writeByte('^');
        try o.emit(value);
    }
    fn fallback(o: *Output) !void {
        const name = o.default orelse return;
        o.default = null;
        const id = refs.resolve(o.store.repo, name, null) catch return;
        try o.tip(.{ .name = name, .id = id, .negative = false });
    }
};

pub fn run(ctx: *Ctx, args: Args) !void {
    if (args.len == 0) return @import("cmd_history.zig").revParse(ctx, args);
    if (eq(args[0], "--sq-quote")) {
        for (args[1..]) |v| {
            try ctx.out.writeByte(' ');
            try shell(ctx.out, v, true);
        }
        return ctx.out.writeByte('\n');
    }
    if (eq(args[0], "--local-env-vars")) return ctx.out.writeAll(env_names);
    if (eq(args[0], "--resolve-git-dir")) {
        if (args.len < 2) ctx.die("--resolve-git-dir requires an argument", .{});
        return resolveDir(ctx, args[1]);
    }
    if (!extended(args)) return @import("cmd_history.zig").revParse(ctx, args);
    var r = ctx.openRepo();
    defer r.deinit();
    var s = refs.Store{ .repo = &r };
    var set = hist.Set{ .store = &s, .err = ctx.err };
    var o = Output{ .ctx = ctx, .store = &s };
    const cwd = try std.process.currentPathAlloc(ctx.io, ctx.gpa);
    var style: enum { normal, absolute, relative } = .normal;
    var paths = false;
    var verify = false;
    var quiet = false;
    var verified: ?hist.Tip = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const v = args[i];
        const k = mem.sliceTo(v, '=');
        const value: Str = if (k.len < v.len) v[k.len + 1 ..] else "";
        if (paths or eq(v, "--")) {
            if (verify) break;
            paths = true;
            try o.fallback();
            if (o.other and o.args) try o.emit(v);
        } else if (eq(k, "--path-format")) {
            if (eq(v, k)) ctx.die("--path-format requires an argument", .{});
            style = if (eq(value, "absolute")) .absolute else if (eq(value, "relative")) .relative else ctx.die("unknown argument to --path-format: {s}", .{value});
        } else if (any(v, &.{ "--git-dir", "--absolute-git-dir", "--git-common-dir", "--show-toplevel", "--git-path" })) {
            var path: ?Str = null;
            if (eq(v, "--git-path")) {
                i += 1;
                if (i == args.len) ctx.die("--git-path requires an argument", .{});
                path = args[i];
            }
            var text = try old.repoInfo(ctx, &s, v, path);
            if (style == .absolute) {
                text = try std.fs.path.resolve(ctx.gpa, &.{ cwd, text });
            } else if ((style == .relative or (eq(v, "--git-common-dir") and r.common == null and r.gitfile_root == null and ctx.env.get("GIT_DIR") == null)) and !eq(v, "--absolute-git-dir")) {
                const target = try std.fs.path.resolve(ctx.gpa, &.{ cwd, text });
                text = try std.fs.path.relativePosix(ctx.gpa, cwd, cwd, target);
                if (text.len == 0) text = if (style == .normal) "." else "./" else if (eq(text, "..") or mem.endsWith(u8, text, "/..")) text = s.fmt("{s}/", .{text});
            }
            try ctx.out.print("{s}\n", .{text});
        } else if (eq(v, "--show-cdup")) {
            if (!eq(try old.repoInfo(ctx, &s, "--is-inside-work-tree", null), "true")) continue;
            const prefix = try old.repoInfo(ctx, &s, "--show-prefix", null);
            for (prefix) |c| if (c == '/') try ctx.out.writeAll("../");
            try ctx.out.writeByte('\n');
            {}
        } else if (any(v, &.{ "--show-prefix", "--is-bare-repository", "--is-inside-work-tree", "--is-inside-git-dir" })) {
            try ctx.out.print("{s}\n", .{try old.repoInfo(ctx, &s, v, null)});
        } else if (eq(v, "--show-superproject-working-tree")) {
            try superproject(ctx, &r);
        } else if (eq(v, "--is-shallow-repository")) {
            const st = r.commonDir().statFile(ctx.io, "shallow", .{}) catch null;
            try ctx.out.print("{s}\n", .{if (st != null and st.?.size > 0) "true" else "false"});
        } else if (eq(k, "--show-object-format")) {
            if (v.len > k.len and !any(value, &.{ "input", "output", "storage" })) ctx.die("unknown mode for --show-object-format: {s}", .{value});
            try ctx.out.print("{t}\n", .{r.algo});
        } else if (eq(v, "--default")) {
            i += 1;
            if (i == args.len) ctx.die("--default requires an argument", .{});
            o.default = args[i];
            {}
        } else if (eq(v, "--flags")) {
            o.args = false;
        } else if (eq(v, "--no-flags")) {
            o.flags = false;
        } else if (eq(v, "--revs-only")) {
            o.other = false;
        } else if (eq(v, "--no-revs")) {
            o.revs = false;
        } else if (eq(v, "--sq")) {
            o.sq = true;
        } else if (eq(v, "--symbolic")) {
            o.symbolic = true;
        } else if (eq(v, "--verify")) {
            verify = true;
        } else if (eq(v, "-q") or eq(v, "--quiet")) {
            quiet = true;
        } else if (eq(k, "--short")) {
            verify = true;
            o.width = std.fmt.parseInt(usize, value, 10) catch 7;
        } else if (eq(v, "--symbolic-full-name") or eq(v, "--abbrev-ref")) {
            o.full = true;
            o.abbrev = eq(v, "--abbrev-ref");
        } else if (eq(k, "--disambiguate")) {
            if (value.len < 4) continue;
            for (try @import("plumbing.zig").inventory(ctx, &r)) |id| {
                var buf: [64]u8 = undefined;
                if (std.ascii.startsWithIgnoreCase(id.hex(&buf), value)) try o.tip(.{ .name = "", .id = id, .negative = false });
            }
        } else if (eq(v, "--bisect")) {
            for (try s.list()) |ref| {
                const good = starts(ref.name, "refs/bisect/good");
                if (good or starts(ref.name, "refs/bisect/bad")) try o.tip(.{ .name = ref.name, .id = ref.value.oid.?, .negative = good });
            }
        } else if (starts(v, "-") and !hist.Set.special(v)) {
            var flag: Str = v;
            if (any(k, &.{ "--since", "--after", "--before", "--until" })) {
                if (@import("refs_date.zig").parse(mem.trimEnd(u8, value, "Z"))) |time| {
                    flag = s.fmt("--{s}-age={d}", .{ if (eq(k, "--since") or eq(k, "--after")) "max" else "min", time });
                } else |_| {}
            }
            const rev = any(mem.sliceTo(flag, '='), &.{
                "--max-count",
                "--max-age",
                "--min-age",
                "--no-merges",
                "--merges",
                "--topo-order",
                "--date-order",
                "--parents",
                "--objects",
                "--objects-edge",
                "--pretty",
                "--header",
                "--dense",
                "--sparse",
                "--bisect",
                "--unpacked",
                "-n",
            }) or starts(flag, "-n");
            const show = o.flags and (if (rev) o.revs else o.other);
            if (show) try o.emit(flag);
            if (eq(v, "-n") and i + 1 < args.len) {
                i += 1;
                if (show) try o.emit(args[i]);
            }
        } else {
            set.tips.clearRetainingCapacity();
            var stage: ?u2 = null;
            if (old.indexRevision(ctx, &r, v, &stage) catch null) |id| {
                try set.tips.append(ctx.gpa, .{ .name = v, .id = id, .negative = set.negate });
            } else set.parse(v) catch {
                if (verify) {
                    if (quiet) ctx.exit(128);
                    ctx.die("Needed a single revision", .{});
                }
                paths = true;
                try o.fallback();
                if (o.other and o.args) {
                    try o.emit(v);
                    std.Io.Dir.cwd().access(ctx.io, v, .{}) catch ctx.die("ambiguous argument '{s}': unknown revision or path not in the working tree.\nUse '--' to separate paths from revisions, like this:\n'git <command> [<revision>...] -- [<file>...]'", .{v});
                }
                continue;
            };
            for (set.tips.items) |t| {
                if (verify) {
                    if (verified != null) {
                        if (quiet) ctx.exit(128);
                        ctx.die("Needed a single revision", .{});
                    }
                    verified = t;
                } else try o.tip(t);
            }
        }
    }
    if (verified) |t| try o.tip(t) else try o.fallback();
    if (verify and o.count != 1) {
        if (quiet) ctx.exit(128);
        ctx.die("Needed a single revision", .{});
    }
}
