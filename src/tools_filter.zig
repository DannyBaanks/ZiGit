//! A parent-before-child history walk. Filters run against a private work tree
//! and index. Nothing publishes until every filter has succeeded.
const std = @import("std");
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const object = @import("object.zig");
const Oid = object.Oid;
const refs = @import("refs.zig");
const hist = @import("history.zig");
const log = @import("log.zig");
const commit = @import("commit.zig");
const ident = @import("commit_ident.zig");
const merge = @import("merge.zig");
const Batch = @import("merge_store.zig").Batch;
const co = @import("cmd_checkout.zig");
const tools = @import("tools.zig");
const fail = tools.fail;
const hex = tools.hex;
const eq = hist.eq;
const starts = hist.starts;
const Str = []const u8;
const Args = []const [:0]const u8;
const cwd = std.Io.Dir.cwd;
const Env = std.process.Environ.Map;
const Ids = std.ArrayList(Oid);
const Target = struct { name: Str, raw: Oid, id: Oid };

const Options = struct {
    env: ?Str = null,
    tree: ?Str = null,
    index: ?Str = null,
    parent: ?Str = null,
    msg: ?Str = null,
    commit: ?Str = null,
    tag: ?Str = null,
    subdir: ?Str = null,
    original: Str = "refs/original",
    dir: Str = ".git-rewrite",
    force: bool = false,
    prune: bool = false,
    revisions: Args = &.{},
    paths: Args = &.{},

    fn parse(c: *Ctx, args: Args) !Options {
        var o = Options{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eq(arg, "--")) {
                i += 1;
                break;
            }
            if (!starts(arg, "-")) break;
            if (eq(arg, "-f") or eq(arg, "--force")) {
                o.force = true;
                continue;
            }
            if (eq(arg, "--prune-empty")) {
                o.prune = true;
                continue;
            }
            if (eq(arg, "--remap-to-ancestor")) continue;
            i += 1;
            if (i == args.len) return fail(c, "usage: git filter-branch [options] [--] [<rev-list options>...]", .{});
            const v = args[i];
            if (eq(arg, "--env-filter")) o.env = v else if (eq(arg, "--tree-filter")) o.tree = v else if (eq(arg, "--index-filter")) o.index = v else if (eq(arg, "--parent-filter")) o.parent = v else if (eq(arg, "--msg-filter")) o.msg = v else if (eq(arg, "--commit-filter")) o.commit = v else if (eq(arg, "--tag-name-filter")) o.tag = v else if (eq(arg, "--subdirectory-filter")) o.subdir = mem.trimEnd(u8, v, "/") else if (eq(arg, "--original")) o.original = mem.trimEnd(u8, v, "/") else if (eq(arg, "-d")) o.dir = v else return fail(c, "usage: git filter-branch [options] [--] [<rev-list options>...]", .{});
        }
        if (o.prune and o.commit != null) return fail(c, "Cannot set --prune-empty and --commit-filter at the same time", .{});
        o.revisions = args[i..];
        for (args[i..], i..) |arg, j| if (eq(arg, "--")) {
            o.revisions = args[i..j];
            var k = j + 1;
            if (k < args.len and eq(args[k], "--")) k += 1;
            o.paths = args[k..];
            break;
        };
        if (o.revisions.len == 0) o.revisions = &.{"HEAD"};
        if (!starts(o.original, "refs/") or !refs.valid(o.original, false, false)) return error.InvalidNamespace;
        return o;
    }
};

const helpers =
    \\map() {
    \\  if test -f "$ZIGIT_MAP/$1"; then cat "$ZIGIT_MAP/$1"; else printf '%s\n' "$1"; fi
    \\}
    \\skip_commit() {
    \\  shift
    \\  while test "$#" -ge 2; do printf '%s\n' "$2"; shift 2; done
    \\}
    \\git_commit_non_empty_tree() {
    \\  if test "$#" = 3 && test "$1" = "$(git rev-parse "$3^{tree}")"; then
    \\    printf '%s\n' "$3"
    \\  elif test "$#" != 1 || test "$1" != "$ZIGIT_EMPTY"; then
    \\    git commit-tree "$@"
    \\  fi
    \\}
    \\exec < "$ZIGIT_INPUT"
    \\
;

const Rewrite = struct {
    c: *Ctx,
    r: *Repo,
    store: *refs.Store,
    opts: Options,
    state: *@import("cmd_index.zig").State,
    dir: Str,
    work: Str,
    env: Env,
    map: std.AutoHashMapUnmanaged(Oid, []const Oid) = .empty,
    updates: std.ArrayList(refs.Update) = .empty,
    empty: Oid,
    fn scratch(s: *Rewrite, name: Str) Str {
        return s.store.fmt("{s}/{s}", .{ s.dir, name });
    }
    fn put(s: *Rewrite, name: Str, data: Str) !void {
        try cwd().writeFile(s.c.io, .{ .sub_path = s.scratch(name), .data = data });
    }
    fn shell(s: *Rewrite, e: *Env, kind: Str, script: Str, input: Str, args: []const Str) !Str {
        const c = s.c;
        try s.put("input", input);
        const argv = try c.gpa.alloc(Str, args.len + 4);
        const code = try mem.concat(c.gpa, u8, &.{ helpers, script });
        @memcpy(argv[0..4], &[_]Str{ "sh", "-c", code, "sh" });
        @memcpy(argv[4..], args);
        const res = try std.process.run(c.gpa, c.io, .{ .argv = argv, .environ_map = e, .cwd = .{ .path = s.work } });
        try c.err.writeAll(res.stderr);
        if (!@import("sub.zig").ok(res)) return fail(c, "{s} filter failed: {s}", .{ kind, script });
        return res.stdout;
    }
    fn setup(s: *Rewrite, originals: []const refs.Ref) !void {
        const c = s.c;
        try cwd().createDir(c.io, s.work, .default_dir);
        try cwd().createDir(c.io, s.scratch("map"), .default_dir);
        try cwd().createDir(c.io, s.scratch("bin"), .default_dir);
        try cwd().symLink(c.io, try std.process.executablePathAlloc(c.io, c.gpa), s.scratch("bin/git"), .{});
        if (mem.indexOfScalar(u8, s.dir, ':') != null) return error.InvalidPath;
        try s.env.put("PATH", s.store.fmt("{s}/bin:{s}", .{ s.dir, c.env.get("PATH") orelse "/usr/bin:/bin" }));
        try s.env.put("GIT_DIR", s.r.path);
        try s.env.put("GIT_WORK_TREE", ".");
        try s.env.put("GIT_INDEX_FILE", s.scratch("index"));
        try s.env.put("ZIGIT_MAP", s.scratch("map"));
        try s.env.put("ZIGIT_INPUT", s.scratch("input"));
        try s.env.put("ZIGIT_EMPTY", try hex(c.gpa, s.empty));
        var backup: std.Io.Writer.Allocating = .init(c.gpa);
        for (originals) |ref| {
            const oid = ref.value.oid orelse continue;
            try backup.writer.print("{s} {s}\n", .{ try hex(c.gpa, oid), ref.name });
        }
        try s.put("backup-refs", backup.written());
    }
    fn environment(s: *Rewrite, rec: *const log.Record) !Env {
        var e = try s.env.clone(s.c.gpa);
        try e.put("GIT_COMMIT", try hex(s.c.gpa, rec.oid));
        inline for (.{ "AUTHOR", "COMMITTER" }, .{ rec.author, rec.committer }) |who, id| {
            try e.put("GIT_" ++ who ++ "_NAME", id.name);
            try e.put("GIT_" ++ who ++ "_EMAIL", id.email);
            try e.put("GIT_" ++ who ++ "_DATE", s.store.fmt("@{s}", .{id.date}));
        }
        if (s.opts.env) |script| {
            const code = s.store.fmt("{s}\nstatus=$?; test \"$status\" = 0 || exit \"$status\"; env -0 > \"$ZIGIT_MAP/../env\"", .{script});
            try s.c.out.writeAll(try s.shell(&e, "env", code, "", &.{}));
            const raw = try cwd().readFileAlloc(s.c.io, s.scratch("env"), s.c.gpa, .unlimited);
            var pairs = mem.tokenizeScalar(u8, raw, 0);
            while (pairs.next()) |pair| {
                const i = mem.indexOfScalar(u8, pair, '=') orelse continue;
                try e.put(pair[0..i], pair[i + 1 ..]);
            }
        }
        return e;
    }
    fn filteredTree(s: *Rewrite, e: *Env, tree: Oid) !Oid {
        const c = s.c;
        if (s.opts.index == null and s.opts.tree == null) return tree;
        if (tree.eql(s.empty)) _ = try s.r.writeObject(.tree, "");
        _ = try tools.checked(c, s.work, e, &.{ "read-tree", try hex(c.gpa, tree) });
        if (s.opts.tree) |script| {
            try cwd().deleteTree(c.io, s.work);
            try cwd().createDir(c.io, s.work, .default_dir);
            _ = try tools.checked(c, s.work, e, &.{ "checkout-index", "-a", "-f" });
            try c.out.writeAll(try s.shell(e, "tree", script, "", &.{}));
            _ = try tools.checked(c, s.work, e, &.{ "add", "-f", "-A", "--", "." });
        }
        if (s.opts.index) |script| try c.out.writeAll(try s.shell(e, "index", script, "", &.{}));
        const raw = try tools.checked(c, s.work, e, &.{"write-tree"});
        return Oid.parseHex(s.r.algo, mem.trimEnd(u8, raw, "\n"));
    }
    fn parents(s: *Rewrite, e: *Env, rec: *const log.Record) ![]const Oid {
        const a = s.c.gpa;
        var ids: Ids = .empty;
        for (rec.parents) |*p| {
            outer: for (s.map.get(p.*) orelse @as([]const Oid, p[0..1])) |id| {
                for (ids.items) |old| if (old.eql(id)) continue :outer;
                try ids.append(a, id);
            }
        }
        if (s.opts.parent) |script| {
            var buf: std.Io.Writer.Allocating = .init(a);
            for (ids.items) |id| try buf.writer.print(" -p {s}", .{try hex(a, id)});
            try buf.writer.writeByte('\n');
            const out = try s.shell(e, "parent", script, buf.written(), &.{});
            ids.clearRetainingCapacity();
            var words = mem.tokenizeAny(u8, out, " \t\r\n");
            while (words.next()) |word| {
                if (!eq(word, "-p")) return error.InvalidParent;
                const id = try refs.resolve(s.r, words.next() orelse return error.InvalidParent, null);
                try ids.append(a, try refs.peel(s.r, id, .commit));
            }
        }
        return ids.items;
    }
    fn rewrite(s: *Rewrite, rec: *const log.Record, base: Oid) ![]const Oid {
        const c = s.c;
        const a = c.gpa;
        var e = try s.environment(rec);
        const tree = try s.filteredTree(&e, base);
        const ps = try s.parents(&e, rec);
        const msg = if (s.opts.msg) |script| try s.shell(&e, "msg", script, rec.message, &.{}) else rec.message;
        var ids: Ids = .empty;
        if (s.opts.commit) |script| {
            var argv: std.ArrayList(Str) = .empty;
            try argv.append(a, try hex(a, tree));
            for (ps) |p| try argv.appendSlice(a, &.{ "-p", try hex(a, p) });
            const out = try s.shell(&e, "commit", script, msg, argv.items);
            var words = mem.tokenizeAny(u8, out, " \t\r\n");
            while (words.next()) |word| try ids.append(a, try refs.peel(s.r, try Oid.parseHex(s.r.algo, word), .commit));
        } else if (s.opts.prune and ps.len <= 1 and tree.eql(if (ps.len == 0) s.empty else try refs.peel(s.r, ps[0], .tree))) {
            return ps;
        } else {
            var ctx = c.*;
            ctx.env = &e;
            const cfg = try refs.readConfig(s.r);
            const author = (try ident.resolve(&ctx, &cfg, "AUTHOR", null, null)).ident;
            const committer = (try ident.resolve(&ctx, &cfg, "COMMITTER", null, null)).ident;
            const data = try commit.build(a, tree, ps, author, committer, msg);
            try ids.append(a, try s.r.writeObject(.commit, data));
        }
        return ids.items;
    }
    // Collapse unchanged path revisions onto the selected parent's mapping.
    fn same(s: *Rewrite, tree: Oid, base: ?Oid) !bool {
        if (s.opts.subdir) |path| {
            const x = refs.treePath(s.r, tree, path) catch |err| if (err == error.NotFound) s.empty else return err;
            const y = if (base) |id| refs.treePath(s.r, id, path) catch |err| if (err == error.NotFound) s.empty else return err else s.empty;
            return x.eql(y);
        }
        if (s.opts.paths.len == 0) return false;
        if (s.opts.paths.len == 1 and (starts(s.opts.paths[0], ":^") or starts(s.opts.paths[0], ":!"))) {
            const left = try merge.tree(s.state, base);
            const right = try merge.tree(s.state, tree);
            for (try co.unionPaths(s.state, &.{ left, right })) |name| {
                if (@import("worktree.zig").selected(&.{s.opts.paths[0][2..]}, name)) continue;
                if (!co.same(left.find(name), right.find(name))) return false;
            }
            return true;
        }
        const f = @import("history_filter.zig").Filter{ .paths = s.opts.paths };
        return f.same(s.r, tree, base);
    }
    fn walk(s: *Rewrite, records: []*const log.Record) !void {
        const c = s.c;
        var count: usize = 0;
        const skips = try c.gpa.alloc(?usize, records.len);
        for (records, skips) |rec, *skip| {
            skip.* = null;
            if (rec.parents.len == 0 and try s.same(rec.tree, null)) skip.* = 0;
            if (s.opts.subdir != null or s.opts.paths.len != 0) for (rec.parents, 0..) |p, i| {
                if (try s.same(rec.tree, try refs.peel(s.r, p, .tree))) {
                    skip.* = i;
                    break;
                }
            };
            if (skip.* == null) count += 1;
        }
        if (count == 0) {
            try c.err.writeAll("Found nothing to rewrite\n");
            return error.Nothing;
        }
        var n: usize = 0;
        for (records, skips) |rec, skip| {
            if (skip) |i| {
                const mapped: []const Oid = if (rec.parents.len == 0) &.{} else s.map.get(rec.parents[i]) orelse rec.parents[i..][0..1];
                try s.map.put(c.gpa, rec.oid, mapped);
                continue;
            }
            n += 1;
            const old = try hex(c.gpa, rec.oid);
            try c.out.print("\rRewrite {s} ({d}/{d}) (0 seconds passed, remaining 0 predicted)    ", .{ old, n, count });
            const base = if (s.opts.subdir) |path| refs.treePath(s.r, rec.tree, path) catch |err| if (err == error.NotFound) try s.r.writeObject(.tree, "") else return err else rec.tree;
            const mapped = try s.rewrite(rec, base);
            try s.map.put(c.gpa, rec.oid, mapped);
            var buf: std.Io.Writer.Allocating = .init(c.gpa);
            for (mapped) |id| try buf.writer.print("{s}\n", .{try hex(c.gpa, id)});
            try s.put(s.store.fmt("map/{s}", .{old}), buf.written());
        }
        try c.out.writeByte('\n');
    }
    fn stage(s: *Rewrite, name: Str, old: ?Oid, next: Oid) !void {
        if (!refs.valid(name, true, false)) return error.InvalidRef;
        for (s.updates.items) |*u| if (eq(u.name, name)) {
            u.new = next;
            return;
        };
        try s.updates.append(s.c.gpa, .{ .name = name, .old = old orelse Oid{ .algo = s.r.algo }, .new = next, .no_deref = true });
    }
    fn tags(s: *Rewrite, originals: []const refs.Ref, script: Str) !void {
        const a = s.c.gpa;
        for (originals) |ref| {
            if (!starts(ref.name, "refs/tags/")) continue;
            const raw = ref.value.oid orelse continue;
            const id = refs.peel(s.r, raw, .commit) catch continue;
            const mapped = s.map.get(id) orelse continue;
            if (mapped.len != 1) continue;
            const name = ref.name[10..];
            var e = try s.env.clone(a);
            try e.put("GIT_COMMIT", try hex(a, id));
            const output = try s.shell(&e, "tag name", script, s.store.fmt("{s}\n", .{name}), &.{});
            const new = mem.trimEnd(u8, output, "\n");
            const dest = s.store.fmt("refs/tags/{s}", .{new});
            var next = mapped[0];
            if (eq(name, new) and next.eql(id) and raw.eql(id)) continue;
            try s.c.out.print("{s} -> {s} ({s} -> {s})\n", .{ name, new, try hex(a, id), try hex(a, next) });
            if (!raw.eql(id)) {
                const obj = try s.r.readObject(&raw);
                const tagpos = mem.indexOf(u8, obj.data, "\ntag ") orelse return error.InvalidTag;
                const start = mem.indexOfScalarPos(u8, obj.data, tagpos + 1, '\n') orelse return error.InvalidTag;
                const end = mem.indexOf(u8, obj.data, "\n-----BEGIN PGP SIGNATURE-----") orelse obj.data.len;
                if (end < obj.data.len) try s.c.err.print("gpg signature stripped from tag object {s}\n", .{try hex(a, raw)});
                const data = s.store.fmt("object {s}\ntype commit\ntag {s}{s}", .{ try hex(a, next), new, obj.data[start..if (end < obj.data.len) end + 1 else end] });
                next = try s.r.writeObject(.tag, data);
            }
            try s.stage(dest, (try s.store.raw(dest)).oid, next);
        }
    }
    fn publish(s: *Rewrite, targets: []const Target, originals: []const refs.Ref, bare: bool) !void {
        const c = s.c;
        const prefix = s.store.fmt("{s}/", .{s.opts.original});
        const zero = Oid{ .algo = s.r.algo };
        if (s.opts.force) for (originals) |ref| {
            if (starts(ref.name, prefix)) try s.stage(ref.name, ref.value.oid, zero);
        };
        for (targets) |t| {
            const ids = s.map.get(t.id) orelse continue;
            if (ids.len > 1) return fail(c, "Cannot rewrite {s} to multiple commits", .{t.name});
            const next = if (ids.len == 0) zero else ids[0];
            if (next.eql(t.id)) {
                try c.err.print("WARNING: Ref '{s}' is unchanged\n", .{t.name});
                continue;
            }
            try c.out.print("Ref '{s}' was {s}\n", .{ t.name, if (ids.len == 0) "deleted" else "rewritten" });
            if (!t.raw.eql(t.id) and starts(t.name, "refs/tags/")) {
                if (s.opts.tag == null) try c.err.writeAll("WARNING: You said to rewrite tagged commits, but not the corresponding tag.\nWARNING: Perhaps use '--tag-name-filter cat' to rewrite the tag.\n");
            } else try s.stage(t.name, t.raw, next);
            try s.stage(s.store.fmt("{s}{s}", .{ prefix, t.name }), null, t.id);
        }
        if (s.opts.tag) |script| try s.tags(originals, script);
        if (s.updates.items.len == 0) return;
        const head = try s.store.follow("HEAD");
        var batch = Batch{ .s = s.state };
        defer batch.deinit();
        const state = s.state;
        var removed: std.ArrayList(Str) = .empty;
        if (!bare) for (s.updates.items) |u| {
            if (!eq(u.name, head.name) or u.new.?.eql(zero)) continue;
            batch = try Batch.begin(state);
            if (!try merge.equal(state, state.idx, try merge.tree(state, head.value.oid))) return error.IndexChanged;
            var target = try merge.tree(state, u.new);
            target.version = state.idx.version;
            for (try co.unionPaths(state, &.{ state.idx, target })) |name| {
                const old = state.idx.find(name);
                const next = target.find(name);
                if (co.same(old, next)) {
                    if (old) |entry| next.?.* = entry.*;
                    continue;
                }
                // Gitlinks change in the index without changing a nested repository.
                if ((old != null and old.?.stat.mode == 0o160000) or (next != null and next.?.stat.mode == 0o160000)) continue;
                try batch.work(name, next, false, false);
                if (next == null) try removed.append(c.gpa, name);
            }
            state.idx = target;
        };
        batch.atomic_refs = true;
        try batch.finish("filter-branch: rewrite", s.updates.items);
        for (removed.items) |name| {
            var parent = std.fs.path.dirname(name);
            while (parent) |dir| {
                cwd().deleteDir(c.io, try state.workPath(dir)) catch break;
                parent = std.fs.path.dirname(dir);
            }
        }
    }
};

pub fn run(c: *Ctx, args: Args) !void {
    var r = c.openRepo();
    defer r.deinit();
    const a = c.gpa;
    const o = try Options.parse(c, args);
    var state = try @import("cmd_index.zig").initState(c, &r, try std.process.currentPathAlloc(c.io, a));
    const bare = refs.boolean(state.cfg.get("core", "bare"), false) and c.env.get("GIT_WORK_TREE") == null;
    if (eq(c.env.get("FILTER_BRANCH_SQUELCH_WARNING") orelse "", "") and c.env.get("GIT_TEST_DISALLOW_ABBREVIATED_OPTIONS") == null) {
        try c.err.writeAll("WARNING: filter-branch rewrites history. Verify the rewritten refs before publishing.\n");
    }
    if (!bare) {
        if (state.prefix.len != 0) return fail(c, "You need to run this command from the toplevel of the working tree.", .{});
        if (!@import("sub.zig").ok(try tools.child(c, state.root, c.env, &.{ "diff", "--quiet", "--" }))) return fail(c, "Cannot rewrite branches: You have unstaged changes.", .{});
        var check = try Batch.begin(&state);
        defer check.deinit();
        if (!try merge.equal(&state, state.idx, try merge.tree(&state, try refs.resolve(&r, "HEAD", null)))) return fail(c, "Cannot rewrite branches: Your index contains uncommitted changes.", .{});
    }
    var store = refs.Store{ .repo = &r };
    const originals = try store.list();
    const prefix = store.fmt("{s}/", .{o.original});
    const root = if (bare) r.path else state.root;
    var dir: Str = try std.fs.path.resolve(a, &.{ root, o.dir });
    if (o.dir.len == 0) return error.InvalidDirectory;
    cwd().createDir(c.io, dir, .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
        if (!o.force) return fail(c, "{s} already exists, please remove it", .{o.dir});
        // Never recursively remove a user-supplied directory.
        dir = store.fmt("{s}/.zigit-rewrite", .{dir});
        try cwd().createDir(c.io, dir, .default_dir);
    };
    defer cwd().deleteTree(c.io, dir) catch {};
    if (!o.force) for (originals) |ref| {
        if (starts(ref.name, prefix)) return fail(c, "Cannot create a new backup.\nA previous backup already exists in {s}\nForce overwriting the backup with -f", .{prefix});
    };
    var set = hist.Set{ .store = &store, .err = c.err };
    for (o.revisions) |v| set.parse(v) catch return fail(c, "fatal: bad revision '{s}'", .{v});
    var walker = log.Walker{ .repo = &r };
    var targets: std.ArrayList(Target) = .empty;
    outer: for (set.tips.items) |tip| {
        const id = refs.peel(&r, tip.id, .commit) catch continue;
        if (tip.negative) {
            try walker.exclude(id);
            continue;
        }
        const m = store.lookup(tip.name) orelse continue;
        if (starts(m.name, prefix)) continue;
        for (targets.items) |t| if (eq(t.name, m.name)) continue :outer;
        try targets.append(a, .{ .name = m.name, .raw = m.oid, .id = id });
        try walker.include(id);
    }
    if (targets.items.len == 0) return fail(c, "You must specify a ref to rewrite.", .{});
    var s = Rewrite{ .r = &r, .c = c, .store = &store, .state = &state, .dir = dir, .work = store.fmt("{s}/t", .{dir}), .env = try c.env.clone(a), .opts = o, .empty = object.hash(r.algo, .tree, "") };
    try s.setup(originals);
    try s.walk(try walker.walk(.{ .order = .topo, .reverse = true }));
    try s.publish(targets.items, originals, bare);
}
