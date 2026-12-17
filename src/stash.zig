const std = @import("std");
const m = @import("maint.zig");
const logs = @import("maint_log.zig");
const refs = @import("refs.zig");
const branch = @import("checkout_branch.zig");
const ci = @import("cmd_index.zig");
const co = @import("cmd_checkout.zig");
const wt = @import("worktree.zig");
const index = @import("index.zig");
const merge = @import("merge.zig");
const Batch = @import("merge_store.zig").Batch;
const Id = @import("object.zig").Oid;
const Record = @import("log.zig").Record;
const Str = []const u8;
const eq = m.eq;
const starts = m.starts;
const ref = "refs/stash";
const Action = enum { push, create, store, list, show, apply, pop, drop, clear, branch };
const Options = struct {
    action: Action = .push,
    include: bool = false,
    keep: bool = false,
    restore: bool = false,
    quiet: bool = false,
    patch: bool = false,
    stat: bool = false,
    num: bool = false,
    only: bool = false,
    limit: usize = std.math.maxInt(usize),
    msg: ?Str = null,
    paths: wt.Names = .empty,
};
fn snapshot(s: *ci.State, path: Str, old: ?*index.Entry) !?index.Entry {
    const stat = try s.stat(path, old) orelse return null;
    if (stat.mode == 0o040000) return error.DirectoryConflict;
    const id = try s.repo.writeObject(.blob, try s.content(path, stat.mode));
    return .{ .path = path, .stat = stat, .oid = id };
}
fn select(matcher: *@import("ignore.zig").Matcher, paths: []const Str, matches: []bool, path: Str) !bool {
    var found = paths.len == 0;
    for (paths, matches) |spec, *matched| {
        const pattern = std.mem.trimEnd(u8, spec, "/");
        if (wt.below(path, pattern) or try matcher.glob(pattern, path)) {
            matched.* = true;
            found = true;
        }
    }
    return found;
}
fn save(g: *m.Graph, s: *ci.State, opt: Options) !void {
    const c = g.c;
    const a = c.gpa;
    var b = try Batch.begin(s);
    defer b.deinit();
    try merge.resolved(s);
    const head = try refs.resolve(g.r, "HEAD", null);
    const base = try merge.tree(s, head);
    const staged = s.idx;
    var work: index.Index = .{};
    var clean = index.Index{ .version = staged.version };
    var extras: index.Index = .{};
    const paths = opt.paths.items;
    var matcher = try @import("ignore.zig").Matcher.init(s);
    const matches = try a.alloc(bool, paths.len);
    @memset(matches, false);
    var changed = false;
    for (try co.unionPaths(s, &.{ base, staged })) |path| {
        const before = base.find(path);
        const entry = staged.find(path);
        const selected = try select(&matcher, paths, matches, path);
        if (!selected) {
            if (entry) |e| {
                try work.put(a, e.*);
                try clean.put(a, e.*);
            }
            continue;
        }
        if (entry) |e| {
            if (e.stat.mode == 0o160000 or e.flags != 0) return error.UnsupportedEntry;
            if (try snapshot(s, path, e)) |file| try work.put(a, file);
        }
        if (!co.same(entry, before) or !co.same(work.find(path), entry)) changed = true;
        if (if (opt.keep or co.same(entry, before)) entry else before) |e| try clean.put(a, e.*);
    }
    if (opt.include) {
        var scan: wt.Scan = .{ .matcher = try @import("ignore.zig").Matcher.init(s), .paths = &.{}, .all = true };
        try scan.run();
        for (scan.files.items) |path| {
            if (std.mem.endsWith(u8, path, "/") or !try select(&matcher, paths, matches, path)) continue;
            if (base.find(path) != null) return error.UntrackedCollision;
            try extras.put(a, (try snapshot(s, path, null)) orelse return error.MissingFile);
        }
    }
    if (!opt.include) for (paths, matches) |path, matched| {
        if (!matched) {
            try c.err.print("error: pathspec ':(,prefix:0){s}' did not match any file(s) known to git\nDid you forget to 'git add'?\n", .{path});
            return error.NoMatch;
        }
    };
    if (!changed and extras.entries.items.len == 0) {
        if (!opt.quiet and opt.action != .create) try c.out.writeAll("No local changes to save\n");
        return;
    }
    const name = (try branch.current(s)) orelse "(no branch)";
    const desc = g.fmt("{s}: {s}", .{ name, try branch.summary(s, head) });
    const msg = if (opt.msg) |msg| g.fmt("On {s}: {s}", .{ name, msg }) else g.fmt("WIP on {s}", .{desc});
    const idx = try merge.make(s, &.{head}, null, g.fmt("index on {s}\n", .{desc}));
    var parents = [_]Id{ head, idx, undefined };
    if (opt.include) {
        s.idx = extras;
        parents[2] = try merge.make(s, &.{}, null, g.fmt("untracked files on {s}\n", .{desc}));
    }
    s.idx = work;
    const id = try merge.make(s, parents[0..if (opt.include) @as(usize, 3) else 2], null, msg);
    if (opt.action == .create) return c.out.print("{x}\n", .{id.bytes()});
    // Stage cleanup against the exact snapshot recorded above. Batch.work
    // refuses changes made after capture, including untracked collisions.
    for (extras.entries.items) |e| try s.idx.put(a, e);
    for (try co.unionPaths(s, &.{ s.idx, clean })) |path| {
        if (!try select(&matcher, paths, matches, path)) continue;
        try b.work(path, clean.find(path), false, false);
    }
    s.idx = clean;
    if (paths.len == 0) try b.state("ORIG_HEAD", g.fmt("{x}\n", .{head.bytes()}));
    b.force_log = true;
    if (paths.len == 0) b.reset_log = head;
    try b.finish(msg, &.{.{ .name = ref, .new = id }});
    if (!opt.quiet) try c.out.print("Saved working directory and index state {s}\n", .{msg});
}
fn restore(g: *m.Graph, s: *ci.State, rec: Record, opt: Options) !bool {
    var b = try Batch.begin(s);
    errdefer if (!b.done) b.deinit();
    try merge.resolved(s);
    const current = s.idx;
    const base = try merge.tree(s, rec.parents[0]);
    const work = try merge.tree(s, rec.oid);
    const staged = try merge.tree(s, rec.parents[1]);
    var result = index.Index{ .version = current.version };
    for (current.entries.items) |e| try result.put(g.c.gpa, e);
    if (opt.restore) {
        if (!try merge.equal(s, base, staged) and !try merge.equal(s, current, staged)) {
            b.reset_log = try refs.resolve(g.r, "HEAD", null);
            try b.state("ORIG_HEAD", g.fmt("{x}\n", .{b.reset_log.?.bytes()}));
        }
        for (try co.unionPaths(s, &.{ base, staged })) |p| {
            const before = base.find(p);
            const after = staged.find(p);
            if (co.same(before, after)) continue;
            if (!co.same(current.find(p), before) and !co.same(current.find(p), after)) return error.IndexConflict;
            if (after) |e| try result.put(g.c.gpa, e.*) else _ = result.remove(p);
        }
    }
    const merged = try merge.apply(&b, base, current, work, .{ "Updated upstream", "Stash base", "Stashed changes" });
    try b.state("AUTO_MERGE", g.fmt("{x}\n", .{merged.auto.bytes()}));
    if (merged.paths.len == 0) {
        if (!opt.restore) for (s.idx.entries.items) |e| {
            if (current.find(e.path) == null) try result.put(g.c.gpa, e);
        };
        // A file restored only to the worktree must not look stat-clean.
        for (b.files.items) |*file| if (file.refresh) |path| {
            if (!co.same(s.idx.find(path), result.find(path))) file.refresh = null;
        };
        s.idx = result;
    }
    if (rec.parents.len == 3) {
        const extra = try merge.tree(s, rec.parents[2]);
        for (extra.entries.items) |*e| {
            if (s.idx.find(e.path) != null or work.find(e.path) != null) return error.UntrackedCollision;
            try b.work(e.path, e, false, false);
        }
    }
    try b.finish("", &.{});
    b.deinit();
    if (!opt.quiet) try (@import("status.zig").Options{}).run(s, &.{}, 0);
    return merged.paths.len == 0;
}
fn update(g: *m.Graph, id: Id, msg: Str) !void {
    var tx = try @import("cmd_refs.zig").transaction(g.c, g.r, msg, true);
    defer tx.deinit();
    try tx.prepare(&.{.{ .name = ref, .new = id }});
    try tx.commitAtomic();
}
pub fn run(g: *m.Graph, args: []const [:0]const u8) !void {
    const c = g.c;
    const cwd = try std.process.currentPathAlloc(c.io, c.gpa);
    var s = try ci.initState(c, g.r, cwd);
    s.cfg = try refs.readConfig(g.r);
    var opt: Options = .{};
    var i: usize = 0;
    if (args.len > 0) if (std.meta.stringToEnum(Action, args[0])) |action| {
        opt.action = action;
        i += 1;
    };
    const legacy = args.len > 0 and eq(args[0], "save");
    if (legacy) i = 1;
    var literal = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (opt.action == .create or (legacy and !starts(arg, "-"))) {
            opt.msg = try std.mem.join(c.gpa, " ", args[i..]);
            break;
        }
        if (opt.action == .list and starts(arg, "-") and arg.len > 1) {
            opt.limit = try std.fmt.parseInt(usize, arg[1..], 10);
            continue;
        }
        if (opt.action == .show) {
            if (eq(arg, "--only-untracked") or eq(arg, "--no-include-untracked") or eq(arg, "--include-untracked") or eq(arg, "-u")) {
                opt.only = eq(arg, "--only-untracked");
                opt.include = !eq(arg, "--no-include-untracked");
                continue;
            }
            if (eq(arg, "--numstat")) {
                opt.num = true;
                continue;
            }
        }
        if (literal or !starts(arg, "-")) {
            if (opt.action == .push and !literal and (args.len == 0 or !eq(args[0], "push"))) return error.BadSubcommand;
            try opt.paths.append(c.gpa, if (opt.action == .push) try s.normalize(if (starts(arg, ":(glob)")) arg[7..] else arg) else arg);
        } else if (eq(arg, "--")) literal = true else if (eq(arg, "-m") or eq(arg, "--message")) {
            i += 1;
            if (i == args.len) return error.MissingMessage;
            opt.msg = args[i];
        } else if (starts(arg, "-m") and arg.len > 2) opt.msg = arg[2..] else if (starts(arg, "--message=")) opt.msg = arg[10..] else if (eq(arg, "--include-untracked")) opt.include = true else if (eq(arg, "--keep-index")) opt.keep = true else if (eq(arg, "--no-keep-index")) opt.keep = false else if (eq(arg, "--quiet")) opt.quiet = true else if (eq(arg, "--index")) opt.restore = true else if (eq(arg, "--stat")) opt.stat = true else if (eq(arg, "--patch") and opt.action == .show) opt.patch = true else {
            for (arg[1..]) |ch| switch (ch) {
                'u' => opt.include = true,
                'k' => opt.keep = true,
                'q' => opt.quiet = true,
                'p' => if (opt.action == .show) {
                    opt.patch = true;
                } else return error.UnsupportedPatch,
                else => return error.BadOption,
            };
        }
    }
    var params = opt.paths.items;
    switch (opt.action) {
        .push, .create => return save(g, &s, opt),
        .list => return logs.stashList(g, opt.limit),
        .clear => {
            if (args.len != 1) {
                try c.err.writeAll("error: git stash clear with arguments is unimplemented\n");
                c.exit(1);
            }
            var store: refs.Store = .{ .repo = g.r };
            if ((try store.raw(ref)).oid != null) try update(g, .{ .algo = g.r.algo }, "");
            return;
        },
        .store => {
            if (params.len != 1) return error.MissingObject;
            const id = try refs.resolve(g.r, params[0], null);
            const rec = try Record.read(g.r, id);
            if (rec.parents.len < 2 or rec.parents.len > 3) c.die("'{x}' is not a stash-like commit", .{id.bytes()});
            return update(g, id, opt.msg orelse "Created via \"git stash store\".");
        },
        .branch => {
            if (params.len == 0) return error.NoBranch;
            params = params[1..];
            opt.restore = true;
        },
        else => {},
    }
    if (params.len > 1) return error.TooManyArguments;
    const spec: Str = if (params.len == 0) "0" else params[0];
    const num = std.fmt.parseInt(usize, spec, 10) catch null;
    const selector = if (num) |n| g.fmt("stash@{{{d}}}", .{n}) else spec;
    const at = if (num) |n| n else if ((starts(spec, "stash@{") or starts(spec, "refs/stash@{")) and std.mem.endsWith(u8, spec, "}")) try std.fmt.parseInt(usize, spec[std.mem.indexOfScalar(u8, spec, '{').? + 1 .. spec.len - 1], 10) else if (eq(spec, "stash") or eq(spec, ref)) @as(usize, 0) else null;
    if ((opt.action == .drop or opt.action == .pop) and at == null) return error.NotStash;
    const id = refs.resolve(g.r, selector, null) catch {
        if (params.len == 0) {
            try c.err.writeAll("No stash entries found.\n");
            c.exit(1);
        }
        return error.BadStash;
    };
    const rec = try Record.read(g.r, id);
    if (rec.parents.len < 2 or rec.parents.len > 3) return error.BadStash;
    if (opt.action == .show) {
        const work = try merge.tree(&s, id);
        var combined = if (opt.only) index.Index{} else work;
        if (opt.include and rec.parents.len == 3) {
            const extra = try merge.tree(&s, rec.parents[2]);
            for (extra.entries.items) |e| {
                if (combined.find(e.path) != null) c.die("worktree and untracked commit have duplicate entries: {s}", .{e.path});
                try combined.put(c.gpa, e);
            }
        }
        return merge.display(&s, if (opt.only) .{} else try merge.tree(&s, rec.parents[0]), combined, c.out, .{ .num = opt.num, .stat = opt.stat or (!opt.patch and !opt.num), .patch = opt.patch });
    }
    if (opt.action == .branch) {
        try co.execute(&s, "checkout", &.{ "-b", try c.gpa.dupeZ(u8, opt.paths.items[0]), try c.gpa.dupeZ(u8, merge.hex(&s, rec.parents[0])) }, cwd);
    }
    if (opt.action != .drop) {
        if (!try restore(g, &s, rec, opt)) {
            if (opt.action == .pop) try c.out.writeAll("The stash entry is kept in case you need it again.\n");
            c.exit(1);
        }
        if (opt.action == .apply or at == null) return;
    }
    try logs.drop(g, at.?, id);
    if (!opt.quiet) try c.out.print("Dropped refs/stash@{{{d}}} ({x})\n", .{ at.?, id.bytes() });
}
