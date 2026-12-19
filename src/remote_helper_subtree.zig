//! Project a commit DAG onto one directory, preserving original identities.
const std = @import("std");
const mem = std.mem;
const t = @import("transport.zig");
const eq = t.eq;
const refs = @import("refs.zig");
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;
const Record = @import("log.zig").Record;
const Str = []const u8;
const Projected = struct { id: Oid, tree: Oid };

fn fatal(c: *Ctx, comptime format: Str, args: anytype) noreturn {
    c.err.print("fatal: " ++ format ++ "\n", args) catch {};
    c.exit(1);
}

fn split(c: *Ctx, r: *Repo, tip: Oid, prefix: Str, annotation: Str, quiet: bool) !Oid {
    // Keep the old -> new map in the same form as git-subtree. Use a fresh
    // directory so a previous process can't supply stale mappings.
    var nonce: [8]u8 = undefined;
    c.io.random(&nonce);
    const name = t.fmt(c, "{d}", .{mem.readInt(u64, &nonce, .little)});
    r.dir.createDir(c.io, "subtree-cache", .default_dir) catch |e| if (e != error.PathAlreadyExists) return e;
    var root = try r.dir.openDir(c.io, "subtree-cache", .{ .follow_symlinks = false });
    defer root.close(c.io);
    try root.createDir(c.io, name, .default_dir);
    var cache = try root.openDir(c.io, name, .{ .follow_symlinks = false });
    defer cache.close(c.io);
    try cache.createDir(c.io, "notree", .default_dir);
    const a = r.gpa;
    var mapped: std.AutoHashMapUnmanaged(Oid, ?Projected) = .empty;
    // Discover joins before projecting any parent. A shared parent may
    // also be reachable through a branch which did not perform the add.
    var walker = @import("log.zig").Walker{ .repo = r };
    try walker.include(tip);
    const records = try walker.walk(.{ .order = .topo });
    for (records) |rec| {
        if (rec.parents.len != 2 or mem.indexOf(u8, rec.message, "git-subtree-mainline: ") == null) continue;
        const main = rec.parents[0];
        const side = rec.parents[1];
        const trailer = t.fmt(c, "\ngit-subtree-dir: {s}\ngit-subtree-mainline: {x}\ngit-subtree-split: {x}\n", .{ prefix, main.bytes(), side.bytes() });
        if (!mem.endsWith(u8, rec.message, trailer)) continue;
        const side_tree = try refs.peel(r, side, .tree);
        const subtree = refs.treePath(r, rec.tree, prefix) catch |e| if (e == error.NotFound) continue else return e;
        if (!subtree.eql(side_tree)) continue;
        for (rec.parents) |id| {
            if (mapped.contains(id)) fatal(c, "cache for {x} already exists!", .{id.bytes()});
            try mapped.put(a, id, .{ .id = side, .tree = side_tree });
            try cache.writeFile(c.io, .{ .sub_path = t.hex(c, id), .data = t.fmt(c, "{x}\n", .{side.bytes()}) });
        }
    }
    // Stop at a seeded parent, but retain its place in the progress
    // sequence. The reverse traversal now sees every mapping exactly once.
    var needed: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    try needed.put(a, tip, {});
    for (records) |rec| {
        if (!needed.contains(rec.oid) or mapped.contains(rec.oid)) continue;
        for (rec.parents) |id| try needed.put(a, id, {});
    }
    mem.reverse(*const Record, records);
    var latest: ?Oid = null;
    var visited: usize = 0;
    var projected_count: usize = 0;
    for (records) |rec| {
        if (!needed.contains(rec.oid)) continue;
        visited += 1;
        if (!quiet) try c.err.print("{d}/{d} ({d}) [0]\r", .{ visited, needed.count(), projected_count });
        if (mapped.contains(rec.oid)) continue;
        projected_count += 1;
        var parents: std.ArrayList(Oid) = .empty;
        var prior: ?Projected = null;
        for (rec.parents) |oid| {
            const p = mapped.get(oid).? orelse continue;
            for (parents.items) |id| {
                if (p.id.eql(id)) break;
            } else try parents.append(a, p.id);
            prior = p;
        }
        const tree = refs.treePath(r, rec.tree, prefix) catch |e| switch (e) {
            error.NotFound => {
                try cache.writeFile(c.io, .{ .sub_path = t.fmt(c, "notree/{x}", .{rec.oid.bytes()}), .data = "1\n" });
                // A continuation of the original, unprefixed side retains
                // its own commit identity when merged back into the host.
                if (prior != null) {
                    try mapped.put(a, rec.oid, .{ .id = rec.oid, .tree = rec.tree });
                    try cache.writeFile(c.io, .{ .sub_path = t.hex(c, rec.oid), .data = t.fmt(c, "{x}\n", .{rec.oid.bytes()}) });
                } else try mapped.put(a, rec.oid, null);
                continue;
            },
            else => return e,
        };
        const kind = (try r.readHeader(&tree)).kind;
        if (kind != .tree) fatal(c, "assertion failed: test {s} = tree -o {s} = commit", .{ @tagName(kind), @tagName(kind) });
        const projected = reuse: {
            if (prior) |p| {
                if (p.tree.eql(tree)) {
                    const graph = t.Graph{ .repo = r };
                    for (parents.items) |parent| {
                        if (!parent.eql(p.id) and !try graph.ancestor(parent, p.id)) break;
                    } else break :reuse p;
                }
            }
            const msg = try mem.concat(a, u8, &.{ annotation, rec.message });
            const data = try @import("commit.zig").build(a, tree, parents.items, rec.author, rec.committer, msg);
            break :reuse Projected{ .id = try r.writeObject(.commit, data), .tree = tree };
        };
        latest = projected.id;
        try mapped.put(a, rec.oid, projected);
        const new = t.fmt(c, "{x}\n", .{projected.id.bytes()});
        try cache.writeFile(c.io, .{ .sub_path = t.hex(c, rec.oid), .data = new });
        try cache.writeFile(c.io, .{ .sub_path = "latest_old", .data = t.fmt(c, "{x}\n", .{rec.oid.bytes()}) });
        try cache.writeFile(c.io, .{ .sub_path = "latest_new", .data = new });
    }
    return latest orelse fatal(c, "no new revisions were found", .{});
}

pub fn run(c: *Ctx, args: []const [:0]const u8) !void {
    var quiet = false;
    var squash = false;
    var message: ?Str = null;
    var prefix: Str = "";
    var annotation: Str = "";
    var branch: ?Str = null;
    var pos: std.ArrayList(Str) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-q") or eq(arg, "--quiet")) {
            quiet = true;
            continue;
        }
        if (eq(arg, "--squash")) {
            squash = true;
            continue;
        }
        if (!t.starts(arg, "-")) {
            try pos.append(c.gpa, arg);
            continue;
        }
        const k = mem.sliceTo(arg, '=');
        const value = if (k.len < arg.len) arg[k.len + 1 ..] else blk: {
            i += 1;
            if (i == args.len) c.usage("git subtree split --prefix=<prefix> [<commit>]");
            break :blk args[i];
        };
        if (eq(k, "-P") or eq(k, "--prefix")) prefix = mem.trimEnd(u8, value, "/") else if (eq(k, "-b") or eq(k, "--branch")) branch = value else if (eq(k, "--annotate")) annotation = value else if (eq(k, "-m") or eq(k, "--message")) message = value else fatal(c, "unknown option '{s}'", .{k});
    }
    const pulling = pos.items.len > 0 and eq(pos.items[0], "pull");
    const merging = pulling or (pos.items.len > 0 and eq(pos.items[0], "merge"));
    const pushing = pos.items.len > 0 and eq(pos.items[0], "push");
    const adding = pos.items.len > 0 and eq(pos.items[0], "add");
    if (merging) {
        if (pos.items.len != 2 + @as(usize, @intFromBool(pulling)) or squash or branch != null or annotation.len != 0) c.usage("git subtree merge --prefix=<prefix> <commit>");
    } else if (pushing) {
        if (pos.items.len != 3) fatal(c, "you must provide <repository> <refspec>", .{});
        if (squash or message != null or branch != null or t.starts(pos.items[1], "-")) c.usage("git subtree push --prefix=<prefix> <repository> <refspec>");
    } else if (adding) {
        if ((pos.items.len != 2 and pos.items.len != 3) or branch != null or annotation.len != 0) c.usage("git subtree add --prefix=<prefix> <commit>");
    } else if (pos.items.len == 0 or !eq(pos.items[0], "split") or pos.items.len > 2 or squash or message != null) c.usage("git subtree split --prefix=<prefix> [<commit>]");
    if (prefix.len == 0) fatal(c, "you must provide the --prefix option.", .{});
    if (!@import("index.zig").validPath(prefix, 0o040000)) fatal(c, "invalid prefix '{s}'", .{prefix});
    if (std.Io.Dir.cwd().statFile(c.io, prefix, .{ .follow_symlinks = !adding })) |_| {
        if (adding) fatal(c, "prefix '{s}' already exists.", .{prefix});
    } else |e| {
        if (e != error.FileNotFound and (adding or (e != error.NotDir and e != error.SymLinkLoop))) return e;
        if (!adding) fatal(c, "'{s}' does not exist; use 'git subtree add'", .{prefix});
    }
    var r = c.openRepo();
    defer r.deinit();
    const fetching = pulling or (adding and pos.items.len == 3);
    if (fetching) {
        const remote = pos.items[1];
        const ref = pos.items[2];
        if (t.starts(remote, "-") or t.starts(ref, "-") or t.starts(ref, "+") or !refs.valid(ref, true, false)) return error.BadRef;
        checkClean(c, &r) catch |err| switch (err) {
            error.Dirty => fatal(c, "working tree has modifications.  Cannot {s}.", .{pos.items[0]}),
            else => return err,
        };
        if (adding) {
            try c.out.print("git fetch {s} {s}\n", .{ remote, ref });
            try c.out.flush();
        }
        @import("cmd_transport.zig").run(c, "fetch", &.{ try c.gpa.dupeZ(u8, remote), try c.gpa.dupeZ(u8, ref) });
        const data = try r.dir.readFileAlloc(c.io, "FETCH_HEAD", c.gpa, .limited(1024 * 1024));
        const line = mem.sliceTo(data, '\n');
        const desc = mem.indexOf(u8, line, "\t\t") orelse return error.BadFetchHead;
        const label = mem.sliceTo(line[desc + 2 ..], ' ');
        if (eq(label, "branch") or eq(label, "tag")) {
            const name = if (t.starts(ref, "refs/heads/")) ref[11..] else if (t.starts(ref, "refs/tags/")) ref[10..] else ref;
            try c.err.print(" * {s:<17} {s:<10} -> FETCH_HEAD\n", .{ label, name });
        }
    }
    var refspec: Str = "";
    var dst: Str = "";
    var rev: Str = if (fetching) "FETCH_HEAD" else if (pos.items.len == 2) pos.items[1] else "HEAD";
    if (pushing) {
        refspec = if (t.starts(pos.items[2], "+")) pos.items[2][1..] else pos.items[2];
        dst = refspec;
        if (mem.indexOfScalar(u8, refspec, ':')) |colon| {
            rev = refspec[0..colon];
            dst = refspec[colon + 1 ..];
        }
        if (!refs.valid(dst, true, false) or t.starts(dst, "-")) fatal(c, "'{s}' does not look like a ref", .{dst});
    }
    if (rev.len == 0) fatal(c, "'' does not refer to a commit", .{});
    const tip = refs.peel(&r, refs.resolve(&r, rev, null) catch fatal(c, "'{s}' does not refer to a commit", .{rev}), .commit) catch fatal(c, "'{s}' does not refer to a commit", .{rev});
    if (merging) {
        checkClean(c, &r) catch |err| switch (err) {
            error.Dirty => fatal(c, "working tree has modifications.  Cannot merge.", .{}),
            else => return err,
        };
        const opt = try std.fmt.allocPrintSentinel(c.gpa, "-Xsubtree={s}", .{prefix}, 0);
        const name = try c.gpa.dupeZ(u8, t.hex(c, tip));
        const msg = message orelse t.fmt(c, "Merge commit '{x}'", .{tip.bytes()});
        return @import("cmd_merge.zig").run(c, "merge", &.{ opt, "--no-edit", "-m", try c.gpa.dupeZ(u8, msg), name });
    }
    if (adding) {
        add(c, &r, tip, prefix, message, squash) catch |err| switch (err) {
            error.Dirty => fatal(c, "working tree has modifications.  Cannot add.", .{}),
            else => return err,
        };
        if (!quiet) try c.err.print("Added dir '{s}'\n", .{prefix});
        return;
    }
    if (pushing) {
        try c.out.print("git push using:  {s} {s}\n", .{ pos.items[1], refspec });
        try c.out.flush();
    }
    const id = try split(c, &r, tip, prefix, annotation, quiet);
    if (pushing) {
        const spec = try std.fmt.allocPrintSentinel(c.gpa, "{x}:refs/heads/{s}", .{ id.bytes(), dst }, 0);
        return @import("cmd_transport.zig").run(c, "push", &.{ try c.gpa.dupeZ(u8, pos.items[1]), spec });
    }
    if (branch) |b| {
        const name = t.fmt(c, "refs/heads/{s}", .{b});
        if (t.starts(b, "-") or !refs.valid(name, false, false)) fatal(c, "invalid branch name '{s}'", .{b});
        var store = refs.Store{ .repo = &r };
        const old = (try store.follow(name)).value.oid orelse Oid{ .algo = r.algo };
        const graph = t.Graph{ .repo = &r };
        if (!old.eql(.{ .algo = r.algo }) and !try graph.ancestor(old, id)) fatal(c, "branch '{s}' is not an ancestor of commit '{x}'.", .{ b, id.bytes() });
        try t.install(c, &r, null, &.{.{ .name = name, .new = id, .old = old, .no_deref = true }}, &.{}, true, "subtree split", null);
        if (!quiet) try c.err.print("{s} branch '{s}'\n", .{ if (old.eql(.{ .algo = r.algo })) @as(Str, "Created") else "Updated", b });
    }
    try c.out.print("{x}\n", .{id.bytes()});
}

// Stage files, index, ORIG_HEAD and the new two-parent commit in the same
// rollback-capable transaction as merge. Never overwrite a dirty index.
fn add(c: *Ctx, r: *Repo, tip: Oid, prefix: Str, message: ?Str, squash: bool) !void {
    const ci = @import("cmd_index.zig");
    const merge = @import("merge.zig");
    var s = try ci.initState(c, r, try std.process.currentPathAlloc(c.io, c.gpa));
    s.cfg = try @import("cmd_config.zig").read(c, r);
    if (s.prefix.len != 0 or refs.boolean(s.cfg.get("core", "bare"), false)) return error.NeedWorktreeRoot;
    const head = try refs.resolve(r, "HEAD", null);
    var batch = try @import("merge_store.zig").Batch.begin(&s);
    defer batch.deinit();
    batch.atomic_refs = true;
    const target = try merge.tree(&s, head);
    try requireClean(&s, target);
    var parent = tip;
    if (squash) {
        var buf: [64]u8 = undefined;
        const short = refs.abbrev(r, tip, 7, &buf);
        const summary = t.fmt(c, "Squashed '{s}/' content from commit {s}\n\ngit-subtree-dir: {s}\ngit-subtree-split: {x}\n", .{ prefix, short, prefix, tip.bytes() });
        var side = s;
        side.idx = try merge.tree(&s, tip);
        parent = try merge.make(&side, &.{}, null, summary);
    }
    var combined = s;
    combined.idx = target;
    try ci.unpack(&combined, try ci.treeObject(r, tip), t.fmt(c, "{s}/", .{prefix}), 0);
    try merge.replace(&batch, combined.idx, false);
    const title = message orelse if (squash)
        t.fmt(c, "Merge commit '{x}' as '{s}'", .{ parent.bytes(), prefix })
    else
        t.fmt(c, "Add '{s}/' from commit '{x}'", .{ prefix, tip.bytes() });
    const body = if (squash) t.fmt(c, "{s}\n", .{title}) else t.fmt(c, "{s}\n\ngit-subtree-dir: {s}\ngit-subtree-mainline: {x}\ngit-subtree-split: {x}\n", .{ title, prefix, head.bytes(), tip.bytes() });
    const id = try merge.make(&s, &.{ head, parent }, null, body);
    try batch.state("ORIG_HEAD", t.fmt(c, "{x}\n", .{head.bytes()}));
    try batch.finish(t.fmt(c, "reset: moving to {x}", .{id.bytes()}), &.{.{ .name = "HEAD", .old = head, .new = id }});
}

fn requireClean(s: *@import("cmd_index.zig").State, target: @import("index.zig").Index) !void {
    if (!try @import("merge.zig").equal(s, s.idx, target)) return error.Dirty;
    for (s.idx.entries.items) |*e| {
        if (e.stage != 0 or try s.changed(e.*, try s.stat(e.path, e))) return error.Dirty;
    }
}

fn checkClean(c: *Ctx, r: *Repo) !void {
    var s = try @import("cmd_index.zig").initState(c, r, try std.process.currentPathAlloc(c.io, c.gpa));
    s.cfg = try @import("cmd_config.zig").read(c, r);
    var batch = try @import("merge_store.zig").Batch.begin(&s);
    defer batch.deinit();
    try requireClean(&s, try @import("merge.zig").tree(&s, try refs.resolve(r, "HEAD", null)));
}
