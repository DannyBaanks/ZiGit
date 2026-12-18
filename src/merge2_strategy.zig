//! Strategies sharing the merge batch. Octopus folds trees privately so
//! an unsupported later head never publishes the earlier partial merge.
const std = @import("std");
const m = @import("merge.zig");
const base = @import("merge_base.zig");
const co = @import("cmd_checkout.zig");
const branch = @import("checkout_branch.zig");
const fmt = branch.fmt;
const State = @import("cmd_index.zig").State;
const Batch = @import("merge_store.zig").Batch;
const Index = @import("index.zig").Index;
const Oid = @import("object.zig").Oid;
const Str = []const u8;
const eq = @import("patch.zig").eq;
pub const Strategy = enum { ort, ours, resolve, octopus, subtree };
pub const Options = struct {
    strategy: ?Strategy = null,
    into: ?Str = null,
    subtree: ?Str = null,
    pub fn parse(o: *Options, s: *State, args: []const Str, i: *usize) !bool {
        const arg = args[i.*];
        if (eq(arg, "-X") or std.mem.startsWith(u8, arg, "-Xsubtree") or std.mem.startsWith(u8, arg, "--strategy-option=")) {
            const value = if (eq(arg, "-X")) blk: {
                i.* += 1;
                if (i.* == args.len) return s.usage("merge");
                break :blk args[i.*];
            } else if (arg[1] == 'X') arg[2..] else arg["--strategy-option=".len..];
            if (eq(value, "subtree")) o.subtree = "" else if (std.mem.startsWith(u8, value, "subtree=")) o.subtree = value[8..] else return s.usage("merge");
            return true;
        }
        const into = eq(arg, "--into-name") or std.mem.startsWith(u8, arg, "--into-name=");
        const value = if (into or eq(arg, "-s") or eq(arg, "--strategy") or std.mem.startsWith(u8, arg, "--strategy=")) blk: {
            if (std.mem.indexOfScalar(u8, arg, '=')) |j| break :blk arg[j + 1 ..];
            i.* += 1;
            if (i.* == args.len) return s.usage("merge");
            break :blk args[i.*];
        } else return false;
        if (into) o.into = value else o.strategy = std.meta.stringToEnum(Strategy, value) orelse return s.fatal("Unsupported merge strategy '{s}'", .{value});
        return true;
    }
};
// For an unambiguous single-directory tree, map incoming and base
// paths into the same coordinate system before rename detection.
fn directory(tree: Index) ?Str {
    if (tree.entries.items.len == 0) return null;
    const first = tree.entries.items[0].path;
    const n = std.mem.indexOfScalar(u8, first, '/') orelse return null;
    for (tree.entries.items) |entry| if (!std.mem.startsWith(u8, entry.path, first[0 .. n + 1])) return null;
    return first[0..n];
}
fn under(tree: Index, prefix: Str) bool {
    const i = tree.lower(prefix);
    return i < tree.entries.items.len and std.mem.startsWith(u8, tree.entries.items[i].path, prefix);
}
fn shift(s: *State, tree: Index, prefix: Str, strip: bool) !Index {
    var result = Index{ .version = tree.version };
    for (tree.entries.items) |entry| {
        var e = entry;
        if (strip) {
            if (!std.mem.startsWith(u8, e.path, prefix)) continue;
            e.path = e.path[prefix.len..];
        } else e.path = fmt(s, "{s}{s}", .{ prefix, e.path });
        if (!@import("index.zig").validPath(e.path, e.stat.mode)) return error.InvalidPath;
        try result.put(s.ctx.gpa, e);
    }
    return result;
}
pub fn alignTrees(s: *State, ancestor: Index, ours: Index, theirs: Index, path: Str) ![2]Index {
    const unchanged = [2]Index{ ancestor, theirs };
    const dir = if (path.len != 0) path else directory(ours) orelse directory(theirs) orelse return unchanged;
    if (!@import("index.zig").validPath(dir, 0)) return error.InvalidPath;
    const prefix = fmt(s, "{s}/", .{dir});
    const strip = under(theirs, prefix);
    if (strip == under(ours, prefix)) return unchanged;
    const shifted = try shift(s, theirs, prefix, strip);
    const orig = if (under(ancestor, prefix) == strip) try shift(s, ancestor, prefix, strip) else ancestor;
    return .{ orig, shifted };
}
pub fn apply(b: *Batch, options: Options, ancestor: Index, ours: Index, theirs: Index, labels: [3]Str, action: *Str) !m.Result {
    const s = b.s;
    const kind = options.strategy orelse .ort;
    if (kind == .subtree or options.subtree != null) {
        if (kind == .subtree) action.* = "Merge made by the 'subtree' strategy.";
        const aligned = try alignTrees(s, ancestor, ours, theirs, options.subtree orelse "");
        return m.apply(b, aligned[0], ours, aligned[1], labels);
    }
    if (kind == .ort) return m.apply(b, ancestor, ours, theirs, labels);
    if (kind == .ours) {
        action.* = "Merge made by the 'ours' strategy.";
        return .{ .auto = .{ .algo = s.repo.algo }, .paths = &.{} };
    }
    const w = s.ctx.out;
    try w.writeAll("Trying really trivial in-index merge...\n");
    var notes: m.Notices = .empty;
    const result = try m.applyTo(s, b, ancestor, ours, theirs, labels, .normal, &notes);
    if (notes.items.len == 0) {
        try w.writeAll("Wonderful.\n");
        action.* = "In-index merge";
    } else {
        try w.writeAll("Nope.\nTrying simple merge.\nSimple merge failed, trying Automatic merge.\n");
        try s.ctx.err.writeAll("error: Merge requires file-level merging\n");
        for (notes.items) |notice| if (eq(notice.kind, "Auto-merging")) try w.writeAll(notice.text);
        for (result.paths) |p| try s.ctx.err.print("ERROR: content conflict in {s}\n", .{p});
        if (result.paths.len != 0) try s.ctx.err.writeAll("fatal: merge program failed\n");
        action.* = "Merge made by the 'resolve' strategy.";
    }
    return result;
}
pub const Multi = struct {
    options: Options,
    msg: ?Str,
    quiet: bool,
    stats: bool,
    no_ff: bool,
    pub fn merge(o: Multi, b: *Batch, tips: []const Oid, names: []const Str, independent: []const Oid) !void {
        const s = b.s;
        const a = s.ctx.gpa;
        const w = s.ctx.out;
        const head = tips[0];
        const original = s.idx;
        const ours = try m.tree(s, head);
        if (!try m.equal(s, original, ours)) return s.fatal("Your index contains uncommitted changes.", .{});
        const keep = independent[0].eql(head);
        const sides = independent[@intFromBool(keep)..];
        const kind = o.options.strategy orelse .octopus;
        if (kind != .octopus and kind != .ours) return s.fatal("Cannot merge more than two heads with this strategy.", .{});
        var parents: std.ArrayList(Oid) = .empty;
        if (keep or o.no_ff or kind == .ours) try parents.append(a, head);
        var labels: std.ArrayList(Str) = .empty;
        var title: std.Io.Writer.Allocating = .init(a);
        var current = ours;
        var tags = true;
        var store = @import("refs.zig").Store{ .repo = s.repo };
        for (sides, 0..) |id, i| {
            const name = for (names, tips[1..]) |n, t| {
                if (t.eql(id)) break n;
            } else unreachable;
            try labels.append(a, name);
            const ref = store.lookup(name);
            tags = tags and ref != null and std.mem.startsWith(u8, ref.?.name, "refs/tags/");
            if (i != 0) try title.writer.writeAll(if (i + 1 == sides.len) " and " else ", ");
            try title.writer.print("'{s}'", .{name});
            if (kind == .octopus) {
                const other = try m.tree(s, id);
                const history = if (parents.items.len == 0) tips[0..1] else parents.items;
                const pair = try std.mem.concat(a, Oid, &.{ &.{id}, history });
                const common = try base.bases(s.repo, pair, .normal);
                if (common.len != 1) return s.fatal("Octopus merge requires a single merge base", .{});
                if (i == 0 and common[0].eql(head)) {
                    try w.print("Fast-forwarding to: {s}\n", .{name});
                    current = other;
                } else {
                    try w.print("Trying simple merge with {s}\n", .{name});
                    var notices: m.Notices = .empty;
                    const result = try m.applyTo(s, null, try m.tree(s, common[0]), current, other, .{ "HEAD", "base", name }, .normal, &notices);
                    if (result.paths.len != 0) return s.fatal("Should not be doing an octopus.", .{});
                    current = s.idx;
                }
            }
            try parents.append(a, id);
        }
        s.idx = original;
        try m.replace(b, current, false);
        const cur = o.options.into orelse try branch.current(s) orelse "HEAD";
        const subject = o.msg orelse fmt(s, "Merge {s} {s}{s}", .{ if (tags) @as(Str, "tags") else "branches", title.written(), if (eq(cur, "master") or eq(cur, "main")) "" else fmt(s, " into {s}", .{cur}) });
        const id = try m.make(s, parents.items, null, fmt(s, "{s}\n", .{std.mem.trimEnd(u8, subject, "\n")}));
        const action = fmt(s, "Merge made by the '{s}' strategy.", .{@tagName(kind)});
        try b.state("ORIG_HEAD", fmt(s, "{s}\n", .{m.hex(s, head)}));
        try b.finish(fmt(s, "merge {s}: {s}", .{ try std.mem.join(a, " ", labels.items), action }), &.{.{ .name = "HEAD", .old = head, .new = id }});
        if (!o.quiet) {
            try w.print("{s}\n", .{action});
            if (o.stats) try m.display(s, ours, current, w, .{ .stat = true, .summary = true });
        }
    }
};
