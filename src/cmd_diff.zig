const std = @import("std");
const sm = @import("sub_diff.zig");
const Ctx = @import("main.zig").Ctx;
const diff = @import("diff.zig");
const index = @import("index.zig");
const tree = @import("tree.zig");
const refs = @import("refs.zig");
const repo_mod = @import("repo.zig");
const Repo = repo_mod.Repo;
const Config = @import("config.zig").Config;
const Oid = @import("object.zig").Oid;
const Work = @import("cmd_index.zig").State;
const List = std.ArrayList(File);
const rename = @import("diff_rename.zig");
const output = @import("diff_output.zig");
const File = output.File;
const Change = output.Change;
const Bytes = []const u8;
const Args = []const [:0]const u8;
const Dir = std.Io.Dir;
fn eq(x: Bytes, y: Bytes) bool {
    return std.mem.eql(u8, x, y);
}
fn value(arg: Bytes, prefix: Bytes) ?Bytes {
    return if (std.mem.startsWith(u8, arg, prefix)) arg[prefix.len..] else null;
}
fn number(s: Bytes) !usize {
    return std.fmt.parseInt(u31, s, 10) catch return error.Usage;
}

pub fn run(ctx: *Ctx, cmd: Bytes, args: Args) void {
    var s = State{ .ctx = ctx, .cmd = cmd, .out = .{ .a = ctx.gpa, .w = ctx.out } };
    s.execute(args) catch |err| switch (err) {
        error.Usage => ctx.usage("git diff [<options>] [<commit> [<commit>]] [--] [<path>...]"),
        error.Reported => ctx.exit(1),
        else => ctx.die("diff: {t}", .{err}),
    };
    if (s.different and s.exit_code) ctx.exit(1);
}

pub fn tool(ctx: *Ctx, args: Args, config: *const @import("sign_tools.zig").Tool) !void {
    var s = State{ .ctx = ctx, .cmd = "diff", .tool_config = config, .out = .{ .a = ctx.gpa, .w = ctx.out } };
    try s.execute(args);
}

const State = struct {
    tool_config: ?*const @import("sign_tools.zig").Tool = null,
    ctx: *Ctx,
    cmd: Bytes,
    out: output.Output,
    operands: std.ArrayList(Bytes) = .empty,
    paths: std.ArrayList(Bytes) = .empty,
    no_index: bool = false,
    textconv: ?bool = null,
    quiet: bool = false,
    reverse: bool = false,
    exit_code: bool = false,
    different: bool = false,
    explicit: bool = false,
    cached: bool = false,
    root: bool = false,
    recurse: bool = false,
    trees: bool = false,
    stdin: bool = false,
    hide_id: bool = false,
    delimiter: bool = false,
    ignore_missing: bool = false,
    ignore_sub: ?sm.Ignore = null,
    work: Work = undefined,
    moves: rename.Options = .{},

    fn defaults(s: *State, cfg: Config) void {
        const o = &s.out;
        o.high = refs.boolean(cfg.get("core", "quotepath"), true);
        if (cfg.get("core", "abbrev")) |n| {
            o.abbrev = if (eq(n, "no")) 64 else std.math.clamp(number(n) catch 7, 4, 64);
            o.raw_len = o.abbrev;
        }
        o.lines.indent = refs.boolean(cfg.get("diff", "indentheuristic"), true);
        if (cfg.get("diff", "renamelimit")) |n| s.moves.limit = number(n) catch 1000;
        if (!eq(s.cmd, "diff")) return;
        if (cfg.get("diff", "submodule")) |v| o.sub_format = std.meta.stringToEnum(sm.Format, v) orelse .short;
        const policy = cfg.get("diff", "renames");
        s.moves.mode = if (std.ascii.eqlIgnoreCase(policy orelse "", "copies")) .copy else if (refs.boolean(policy, true)) .rename else .off;
        if (cfg.get("diff", "context")) |n| o.lines.context = number(n) catch 3;
        if (cfg.get("diff", "interhunkcontext")) |n| o.lines.inter = number(n) catch 0;
        if (cfg.get("diff", "statnamewidth")) |n| o.stat.names = number(n) catch 0;
        if (cfg.get("diff", "statgraphwidth")) |n| o.stat.graph = number(n) catch 0;
        if (cfg.get("diff", "algorithm")) |alg| o.lines.algorithm = std.meta.stringToEnum(@TypeOf(o.lines.algorithm), alg) orelse .myers;
        if (refs.boolean(cfg.get("diff", "noprefix"), false)) {
            o.src = "";
            o.dst = "";
        }
    }

    fn parse(s: *State, args: Args) !void {
        const o = &s.out;
        if (!eq(s.cmd, "diff")) {
            o.raw_len = 64;
        } else if (s.ctx.env.get("COLUMNS")) |cols| {
            const n = number(cols) catch 0;
            if (n != 0) o.stat.width = n;
        }
        o.ellipsis = refs.boolean(s.ctx.env.get("GIT_PRINT_SHA1_ELLIPSIS"), false);
        var literal = false;
        var limit_arg = false;
        for (args) |arg| {
            if (limit_arg) {
                s.moves.limit = try number(arg);
                limit_arg = false;
                continue;
            }
            if (literal) {
                try s.paths.append(s.ctx.gpa, arg);
                continue;
            }
            if (eq(arg, "--")) {
                literal = true;
                s.delimiter = true;
                continue;
            }
            if (arg.len < 2 or arg[0] != '-') {
                try s.operands.append(s.ctx.gpa, arg);
                continue;
            }
            if (eq(arg, "--submodule")) {
                o.sub_format = .log;
            } else if (value(arg, "--submodule=")) |v| {
                o.sub_format = std.meta.stringToEnum(sm.Format, v) orelse return error.Usage;
            } else if (eq(arg, "--ignore-submodules")) {
                s.ignore_sub = .all;
            } else if (value(arg, "--ignore-submodules=")) |v| {
                s.ignore_sub = std.meta.stringToEnum(sm.Ignore, v) orelse return error.Usage;
            } else if (eq(arg, "--root")) {
                s.root = true;
            } else if (eq(arg, "--no-commit-id")) {
                s.hide_id = true;
            } else if (eq(arg, "--stdin")) {
                s.stdin = true;
            } else if (eq(arg, "--cached") or eq(arg, "--staged")) {
                s.cached = true;
            } else if (eq(arg, "--no-index")) {
                s.no_index = true;
                s.exit_code = true;
            } else if (eq(arg, "--quiet")) {
                s.quiet = true;
                s.exit_code = true;
            } else if (eq(arg, "--exit-code")) {
                s.exit_code = true;
            } else if (eq(arg, "--no-color") or eq(arg, "--color=never")) {
                continue;
            } else if (eq(arg, "--no-renames")) {
                s.moves.mode = .off;
            } else if (eq(arg, "--find-renames")) {
                try s.moves.enable(false, "");
            } else if (value(arg, "--find-renames=")) |v| {
                try s.moves.enable(false, v);
            } else if (eq(arg, "--find-copies")) {
                try s.moves.enable(true, "");
            } else if (value(arg, "--find-copies=")) |v| {
                try s.moves.enable(true, v);
            } else if (eq(arg, "--find-copies-harder")) {
                s.moves.mode = .harder;
            } else if (eq(arg, "--no-rename-empty") or eq(arg, "--rename-empty")) {
                s.moves.empty = eq(arg, "--rename-empty");
            } else if (eq(arg, "--default-prefix")) {
                o.src = "a/";
                o.dst = "b/";
            } else if (eq(arg, "--no-prefix")) {
                o.src = "";
                o.dst = "";
            } else if (value(arg, "--src-prefix=")) |v| {
                o.src = v;
            } else if (value(arg, "--dst-prefix=")) |v| {
                o.dst = v;
            } else if (eq(arg, "--ignore-cr-at-eol")) {
                o.lines.space.include(.cr);
            } else if (eq(arg, "--ignore-space-at-eol")) {
                o.lines.space.include(.eol);
            } else if (eq(arg, "--ignore-space-change")) {
                o.lines.space.include(.change);
            } else if (eq(arg, "--ignore-all-space")) {
                o.lines.space.include(.all);
            } else if (eq(arg, "--textconv") or eq(arg, "--no-textconv")) {
                s.textconv = eq(arg, "--textconv");
            } else if (eq(arg, "--text")) {
                o.text = true;
            } else if (eq(arg, "--minimal") or eq(arg, "--diff-algorithm=minimal")) {
                o.lines.algorithm = .minimal;
            } else if (eq(arg, "--patience") or eq(arg, "--diff-algorithm=patience")) {
                o.lines.algorithm = .patience;
            } else if (eq(arg, "--histogram") or eq(arg, "--diff-algorithm=histogram")) {
                o.lines.algorithm = .histogram;
            } else if (eq(arg, "--diff-algorithm=myers") or eq(arg, "--diff-algorithm=default")) {
                o.lines.algorithm = .myers;
            } else if (eq(arg, "--no-indent-heuristic")) {
                o.lines.indent = false;
            } else if (eq(arg, "--indent-heuristic")) {
                o.lines.indent = true;
            } else if (value(arg, "--inter-hunk-context=")) |v| {
                o.lines.inter = try number(v);
            } else if (eq(arg, "--full-index")) {
                o.full = true;
            } else if (eq(arg, "--no-abbrev")) {
                o.raw_len = 64;
            } else if (eq(arg, "--abbrev")) {
                o.raw_len = o.abbrev;
            } else if (value(arg, "--abbrev=")) |v| {
                o.abbrev = std.math.clamp(try number(v), 4, 64);
                o.raw_len = o.abbrev;
            } else if (arg[1] != '-') {
                for (arg[1..], 2..) |c, next| switch (c) {
                    'M', 'C' => {
                        try s.moves.enable(c == 'C', arg[next..]);
                        break;
                    },
                    'l' => {
                        if (next == arg.len) limit_arg = true else s.moves.limit = try number(arg[next..]);
                        break;
                    },
                    'r' => s.recurse = true,
                    't' => {
                        s.recurse = true;
                        s.trees = true;
                    },
                    'q' => if (eq(s.cmd, "diff-files")) {
                        // Git 2.43 accepts -q and still lists removed files.
                    } else return error.Usage,
                    'm' => if (eq(s.cmd, "diff-index")) {
                        s.ignore_missing = true;
                    } else return error.Usage,
                    'b' => o.lines.space.include(.change),
                    'w' => o.lines.space.include(.all),
                    'z' => o.zero = true,
                    'R' => s.reverse = !s.reverse,
                    'a' => o.text = true,
                    's' => {
                        s.explicit = true;
                        o.fmt = .{};
                    },
                    'u', 'p' => o.fmt.patch = true,
                    'U' => {
                        o.fmt.patch = true;
                        if (next < arg.len) o.lines.context = try number(arg[next..]);
                        break;
                    },
                    else => return error.Usage,
                };
            } else if (eq(arg, "--stat")) {
                o.fmt.stat = true;
            } else if (eq(arg, "--shortstat")) {
                o.fmt.short = true;
            } else if (eq(arg, "--numstat")) {
                o.fmt.num = true;
            } else if (eq(arg, "--summary")) {
                o.fmt.summary = true;
            } else if (eq(arg, "--compact-summary")) {
                o.stat.compact = true;
                o.fmt.stat = true;
            } else if (eq(arg, "--patch-with-stat")) {
                o.fmt.patch = true;
                o.fmt.stat = true;
            } else if (value(arg, "--stat=")) |v| {
                var fields = std.mem.splitScalar(u8, v, ',');
                if (fields.next()) |w| {
                    if (w.len > 0) o.stat.width = try number(w);
                }
                if (fields.next()) |w| {
                    if (w.len > 0) o.stat.names = try number(w);
                }
                if (fields.next()) |w| o.stat.count = try number(w);
                if (fields.next() != null) return error.Usage;
                o.fmt.stat = true;
            } else if (value(arg, "--stat-width=")) |v| {
                o.stat.width = try number(v);
                o.fmt.stat = true;
            } else if (value(arg, "--stat-name-width=")) |v| {
                o.stat.names = try number(v);
                o.fmt.stat = true;
            } else if (value(arg, "--stat-graph-width=")) |v| {
                o.stat.graph = try number(v);
                o.fmt.stat = true;
            } else if (value(arg, "--stat-count=")) |v| {
                o.stat.count = try number(v);
                o.fmt.stat = true;
            } else if (eq(arg, "--raw")) {
                o.fmt.raw = true;
            } else if (eq(arg, "--name-only")) {
                o.fmt.names = true;
            } else if (eq(arg, "--name-status")) {
                o.fmt.status = true;
            } else if (eq(arg, "--no-patch")) {
                s.explicit = true;
                o.fmt = .{};
            } else if (eq(arg, "--patch") or eq(arg, "--unified")) {
                o.fmt.patch = true;
            } else if (eq(arg, "--patch-with-raw")) {
                o.fmt.raw = true;
                o.fmt.patch = true;
            } else if (value(arg, "--unified=")) |v| {
                o.lines.context = try number(v);
                o.fmt.patch = true;
            } else return error.Usage;
        }
        if (limit_arg) return error.Usage;
        if (o.fmt.names and o.fmt.status) s.ctx.die("options '--name-only', '--name-status', '--check', and '-s' cannot be used together", .{});
        if (s.ctx.env.get("GIT_DIFF_OPTS")) |opts| {
            if (value(opts, "--unified=") orelse value(opts, "-u")) |n| o.lines.context = number(n) catch o.lines.context;
        }
        if (o.stat.width == 0) o.stat.width = 80;
        if (!s.explicit and std.meta.eql(o.fmt, output.Formats{})) {
            if (eq(s.cmd, "diff")) o.fmt.patch = true else o.fmt.raw = true;
        }
        if (!eq(s.cmd, "diff-tree") or (!(o.fmt.names or o.fmt.status) and (o.fmt.patch or o.fmt.stats() or o.fmt.summary))) s.recurse = true;
        if (s.reverse) std.mem.swap(Bytes, &o.src, &o.dst);
    }

    fn disk(s: *State, path: Bytes) !File {
        const algo = if (s.out.repo) |repo| repo.algo else .sha1;
        if (eq(path, "/dev/null")) return File.missing(path, algo);
        if (eq(path, "-")) {
            var f = File.disk("-", 0o100644, algo, s.ctx.readStdin());
            f.stdin = true;
            return f;
        }
        const cwd = Dir.cwd();
        const io = s.ctx.io;
        const a = s.ctx.gpa;
        const st = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch {
            try s.ctx.err.print("error: Could not access '{s}'\n", .{path});
            return error.Reported;
        };
        if (st.kind == .sym_link) {
            const buf = try a.alloc(u8, std.fs.max_path_bytes);
            return File.disk(path, 0o120000, algo, buf[0..try cwd.readLink(io, path, buf)]);
        }
        if (st.kind != .file) return error.UnsupportedFile;
        const data = try cwd.readFileAlloc(io, path, a, .unlimited);
        return File.disk(path, if (std.Io.File.Permissions.has_executable_bit and st.permissions.toMode() & 0o100 != 0) 0o100755 else 0o100644, algo, data);
    }

    fn equivalent(s: *State, c: *Change) !bool {
        if (c.move != .none or c.old.mode != c.new.mode or c.old.mode == 0o40000) return false;
        const x = try c.old.load(s.out.repo);
        const y = try c.new.load(s.out.repo);
        if (!s.out.text and c.isBinary(x, y)) return false;
        var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer temp.deinit();
        const script = try diff.compare(temp.allocator(), x, y, s.out.lines);
        return script.edits.len == 0;
    }

    fn display(s: *State, queue: []Change) !void {
        var changes = queue;
        const f = s.out.fmt;
        if (!s.no_index and (f.patch or f.stats() or s.out.lines.space != .exact)) {
            for (queue) |*c| try @import("convert_filter.zig").prepareDiff(&s.work, c, s.textconv orelse eq(s.cmd, "diff"));
        }
        if (s.out.lines.space != .exact and (s.quiet or !(f.status or f.names or f.raw))) {
            var n: usize = 0;
            for (queue) |*c| {
                if (try s.equivalent(c)) continue;
                queue[n] = c.*;
                n += 1;
            }
            changes = queue[0..n];
        }
        if (changes.len == 0) return;
        s.different = true;
        if (s.quiet) return;

        if (s.tool_config) |config| {
            if (s.no_index) return error.Usage;
            return @import("sign_tools.zig").diff(config, &s.work, changes);
        }
        try s.out.show(changes);
    }

    fn execute(s: *State, args: Args) !void {
        var failure: repo_mod.OpenFailure = .{};
        var found: ?Repo = repo_mod.open(s.ctx.io, s.ctx.gpa, s.ctx.env, &failure) catch |err| switch (err) {
            error.NotARepository => null,
            else => s.ctx.openRepo(),
        };
        defer if (found) |*r| r.deinit();
        const cfg = if (found) |*r| try @import("cmd_config.zig").effective(s.ctx, @import("attr.zig").commonPath(r)) else Config{};
        if (found) |*r| s.out.repo = r;
        s.defaults(cfg);
        try s.parse(args);
        if (s.no_index) {
            try s.operands.appendSlice(s.ctx.gpa, s.paths.items);
            const paths = s.operands.items;
            if (paths.len != 2) return error.Usage;
            var c = Change{ .old = try s.disk(paths[0]), .new = try s.disk(paths[1]) };
            if (s.reverse) std.mem.swap(File, &c.old, &c.new);
            if (!c.same()) try s.display((&c)[0..1]);
            return;
        }
        if (found == null) s.ctx.die("not a git repository (or any of the parent directories): .git", .{});
        const repo = &found.?;
        const a = s.ctx.gpa;
        const cwd = try std.process.currentPathAlloc(s.ctx.io, a);
        const root = if (s.ctx.env.get("GIT_WORK_TREE")) |p| try std.fs.path.resolve(a, &.{ cwd, p }) else repo.gitfile_root orelse
            if (eq(std.fs.path.basename(repo.path), ".git")) std.fs.path.dirname(repo.path).? else cwd;
        const prefix = if (cwd.len > root.len and std.mem.startsWith(u8, cwd, root) and cwd[root.len] == '/') cwd[root.len + 1 ..] else "";
        s.work = .{ .ctx = s.ctx, .repo = repo, .root = root, .prefix = prefix, .cfg = cfg };
        s.out.sub_state = &s.work;
        var revs: [2]Oid = undefined;
        var count: usize = 0;
        var path_mode = eq(s.cmd, "diff-files");
        for (s.operands.items) |arg| {
            if (!path_mode and count == 0) {
                if (std.mem.indexOf(u8, arg, "..")) |i| {
                    if (i + 2 < arg.len and arg[i + 2] == '.') return error.Usage;
                    revs[0] = try refs.resolve(repo, if (i == 0) "HEAD" else arg[0..i], s.ctx.err);
                    revs[1] = try refs.resolve(repo, if (i + 2 == arg.len) "HEAD" else arg[i + 2 ..], s.ctx.err);
                    count = 2;
                    continue;
                }
            }
            if (!path_mode and count < 2) {
                if (refs.resolve(repo, arg, s.ctx.err)) |id| {
                    revs[count] = id;
                    count += 1;
                    continue;
                } else |_| {}
            }
            if (s.delimiter) s.ctx.die("bad revision '{s}'", .{arg});
            _ = Dir.cwd().statFile(s.ctx.io, arg, .{ .follow_symlinks = false }) catch
                s.ctx.die("ambiguous argument '{s}': unknown revision or path not in the working tree.\nUse '--' to separate paths from revisions, like this:\n'git <command> [<revision>...] -- [<file>...]'", .{arg});
            path_mode = true;
            try s.paths.append(a, arg);
        }
        for (s.paths.items) |*p| p.* = try s.work.normalize(p.*);
        if (eq(s.cmd, "diff-tree")) {
            if (count == 1) try s.commit(revs[0]) else if (count == 2) try s.compareTrees(revs[0], revs[1], null) else if (!s.stdin) return error.Usage;
            if (s.stdin) {
                var input = std.mem.splitScalar(u8, s.ctx.readStdin(), '\n');
                while (input.next()) |line| {
                    if (line.len == 0) continue;
                    if (line.len == 2 * repo.algo.hexLen() + 1 and line[repo.algo.hexLen()] == ' ') {
                        const from = try Oid.parseHex(repo.algo, line[0..repo.algo.hexLen()]);
                        const to = try Oid.parseHex(repo.algo, line[repo.algo.hexLen() + 1 ..]);
                        try s.out.w.print("{s} {s}\n", .{ line[0..repo.algo.hexLen()], line[repo.algo.hexLen() + 1 ..] });
                        try s.compareTrees(from, to, null);
                        continue;
                    }
                    const id = Oid.parseHex(repo.algo, line) catch {
                        try s.out.w.print("{s}\n", .{line});
                        continue;
                    };
                    try s.commit(id);
                }
            }
        } else if (count == 2) {
            if (s.cached or !eq(s.cmd, "diff")) return error.Usage;
            try s.compareTrees(revs[0], revs[1], null);
        } else {
            if (eq(s.cmd, "diff-index") and count == 0) return error.Usage;
            const base = if (count == 1) revs[0] else if (s.cached) refs.resolve(repo, "HEAD", null) catch null else null;
            try s.tracked(base);
        }
    }

    fn commit(s: *State, id: Oid) !void {
        const repo = s.work.repo;
        const tip = try refs.peel(repo, id, .commit);
        const obj = try repo.readObject(&tip);
        var lines = std.mem.splitScalar(u8, obj.data, '\n');
        _ = lines.next();
        var parent: ?Oid = null;
        while (lines.next()) |line| {
            const raw = value(line, "parent ") orelse break;
            if (parent != null) return; // Default diff-tree suppresses merges.
            parent = try Oid.parseHex(repo.algo, raw);
        }
        if (parent != null or s.root) try s.compareTrees(parent, tip, tip);
    }

    fn under(path: Bytes, dir: Bytes) bool {
        return dir.len == 0 or (std.mem.startsWith(u8, path, dir) and
            (path.len == dir.len or path[dir.len] == '/' or dir[dir.len - 1] == '/'));
    }

    fn selected(s: *State, path: Bytes, is_tree: bool) bool {
        for (s.paths.items) |spec| {
            if (under(path, spec) or (is_tree and under(spec, path))) return true;
        }
        return s.paths.items.len == 0;
    }

    fn flatten(s: *State, list: *List, id: Oid, prefix: Bytes, depth: usize) anyerror!void {
        if (depth > 256) return error.TooDeep;
        const r = s.work.repo;
        const obj = try r.readObject(&id);
        if (obj.kind != .tree) return error.ExpectedTree;
        var iter = tree.iterate(r.algo, obj.data);
        while (try iter.next()) |entry| {
            const path = try std.mem.concat(r.gpa, u8, &.{ prefix, entry.name });
            if (!s.selected(path, entry.isTree())) continue;
            if (!entry.isTree() or !s.recurse or s.trees)
                try list.append(r.gpa, .{ .path = path, .mode = entry.mode, .oid = entry.oid });
            if (entry.isTree() and s.recurse)
                try s.flatten(list, entry.oid, try std.mem.concat(r.gpa, u8, &.{ path, "/" }), depth + 1);
        }
    }

    fn snapshot(s: *State, base: ?Oid) !List {
        var list: List = .empty;
        if (base) |id| try s.flatten(&list, try refs.peel(s.work.repo, id, .tree), "", 0);
        return list;
    }

    fn compareTrees(s: *State, base: ?Oid, tip: Oid, header: ?Oid) !void {
        const old = try s.snapshot(base);
        const new = try s.snapshot(tip);
        try s.join(old.items, new.items, header);
    }

    fn tracked(s: *State, base: ?Oid) !void {
        const r = s.work.repo;
        const path = s.ctx.env.get("GIT_INDEX_FILE") orelse try std.fs.path.join(r.gpa, &.{ r.path, "index" });
        const data = Dir.cwd().readFileAlloc(r.io, path, r.gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (data) |bytes| s.work.idx = try index.Index.decode(r.gpa, r.algo, bytes, s.ctx.err);
        var old = try s.snapshot(base);
        var new: List = .empty;
        for (s.work.idx.entries.items) |*e| {
            if (!s.selected(e.path, false)) continue;
            if (e.stage != 0) {
                if (s.work.idx.find(e.path).? != e) continue;
                s.different = true;
                if (s.tool_config != null and !s.cached) {
                    if (try s.work.stat(e.path, e)) |st| {
                        const f = File.disk(e.path, st.mode, r.algo, try s.work.content(e.path, st.mode));
                        var change = Change{ .old = File.missing(e.path, r.algo), .new = f };
                        try s.display((&change)[0..1]);
                    }
                } else if (!s.quiet and s.tool_config == null) try @import("merge_diff.zig").show(&s.work, s.out, e.path, s.cached);
                if (base != null) for (old.items) |file| {
                    if (eq(file.path, e.path)) try new.append(r.gpa, file);
                };
                continue;
            }
            const staged = File{ .path = e.path, .mode = e.stat.mode, .oid = e.oid };
            const intent = e.flags & index.intent != 0;
            if (s.cached) {
                if (!intent or eq(s.cmd, "diff-index")) try new.append(r.gpa, staged);
                continue;
            }
            if (base == null and !intent) try old.append(r.gpa, staged);
            if (e.flags & (index.assume | index.skip) != 0) {
                try new.append(r.gpa, staged);
                continue;
            }
            const st = s.work.stat(e.path, e) catch |err| switch (err) {
                error.BeyondLink => null,
                else => return err,
            };
            if (st == null or st.?.mode == 0o40000) {
                if (st != null and e.stat.mode == 0o160000) {
                    var current = staged;
                    const ignore = try sm.mode(&s.work, e.path, s.ignore_sub, .untracked);
                    if (ignore != .all) {
                        if (try @import("scale_gitlink.zig").head(&s.work, e.path)) |id| {
                            current.oid = id;
                            current.working = !id.eql(e.oid);
                            current.sub = try sm.inspect(&s.work, e.path, ignore, false);
                        }
                    }
                    try new.append(r.gpa, current);
                } else if (s.ignore_missing) try new.append(r.gpa, staged);
                continue;
            }
            const mode = st.?.mode;
            const raw = try s.work.content(e.path, mode);
            const contents = try @import("convert.zig").clean(&s.work, e.path, mode, raw, if (std.meta.eql(st.?, e.stat)) .inspect else .diff);
            var current = File.disk(e.path, mode, r.algo, contents);
            // Plumbing exposes stale stat entries. Porcelain checks their
            // contents before deciding whether to show a difference.
            const dirty = st.?.mtime != e.stat.mtime or st.?.size != e.stat.size or
                st.?.ino != e.stat.ino or st.?.uid != e.stat.uid or st.?.gid != e.stat.gid or
                (refs.boolean(s.work.cfg.get("core", "trustctime"), true) and st.?.ctime != e.stat.ctime);
            if (!intent and (!dirty or eq(s.cmd, "diff")) and mode == e.stat.mode and current.oid.eql(e.oid)) {
                r.gpa.free(contents);
                current = staged;
            }
            try new.append(r.gpa, current);
        }
        try s.join(old.items, new.items, null);
    }

    // Both snapshots are already in Git path order. Tree records (when
    // requested) sort just before their children.
    fn join(s: *State, left: []const File, right: []const File, header: ?Oid) !void {
        var changes: std.ArrayList(Change) = .empty;
        var i: usize = 0;
        var j: usize = 0;
        while (i < left.len or j < right.len) {
            const order: std.math.Order = if (i == left.len) .gt else if (j == right.len) .lt else tree.entryOrder(left[i].path, left[i].mode == 0o40000, right[j].path, right[j].mode == 0o40000);
            const c = Change{
                .old = if (order == .gt) File.missing(right[j].path, right[j].oid.algo) else left[i],
                .new = if (order == .lt) File.missing(left[i].path, left[i].oid.algo) else right[j],
            };
            if (order != .gt) i += 1;
            if (order != .lt) j += 1;
            if ((c.old.mode == 0o160000 or c.new.mode == 0o160000) and try sm.mode(&s.work, c.path(), s.ignore_sub, .untracked) == .all) continue;
            // Plumbing reports a tentative difference when the working file
            // changed relative to the index, even if it matches the tree.
            if (s.moves.mode == .harder or !c.same() or (c.new.working and !eq(s.cmd, "diff"))) try changes.append(s.ctx.gpa, c);
        }
        if (s.reverse) for (changes.items) |*c| std.mem.swap(File, &c.old, &c.new);
        const queue = if (s.moves.mode == .off) changes.items else try rename.detect(s.out, s.ctx.err, changes.items, s.moves);
        if (header != null and !s.hide_id and queue.len != 0) {
            var buf: [64]u8 = undefined;
            try s.out.w.writeAll(header.?.hex(&buf));
            try s.out.w.writeByte(s.out.term());
        }
        try s.display(queue);
    }
};
