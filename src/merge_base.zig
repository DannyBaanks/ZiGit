const std = @import("std");
const refs = @import("refs.zig");
const log = @import("log.zig");
const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const Mode = enum { normal, independent, octopus, ancestor, fork };
const Mark = struct { bits: []u8, hidden: bool = false };
const Marks = std.AutoHashMapUnmanaged(Oid, Mark);

fn mark(r: *const Repo, map: *Marks, id: Oid, width: usize) !*Mark {
    const item = try map.getOrPut(r.gpa, id);
    if (!item.found_existing) {
        item.value_ptr.* = .{ .bits = try r.gpa.alloc(u8, width) };
        @memset(item.value_ptr.bits, 0);
    }
    return item.value_ptr;
}

fn newer(_: void, a: *const log.Record, b: *const log.Record) bool {
    return a.time > b.time;
}

// Propagate reachability in child-before-parent order, even with skewed
// clocks. A common descendant permanently disqualifies its ancestors.
pub fn bases(r: *const Repo, ids: []const Oid, mode: Mode) ![]Oid {
    const a = r.gpa;
    var graph = log.Walker{ .repo = r };
    var map: Marks = .empty;
    const count = if (mode == .octopus) ids.len else if (mode == .independent) @as(usize, 1) else 2;
    const width = (count + 7) / 8;
    for (ids, 0..) |id, i| {
        try graph.include(id);
        const n = @min(i, count - 1);
        (try mark(r, &map, id, width)).bits[n / 8] |= @as(u8, 1) << @intCast(n % 8);
    }
    var candidates: std.ArrayList(*const log.Record) = .empty;
    for (try graph.walk(.{ .order = .date })) |rec| {
        const m = map.get(rec.oid).?;
        var seen: usize = 0;
        for (m.bits) |b| seen += @popCount(b);
        const common = seen == count;
        if (common and !m.hidden) try candidates.append(a, rec);
        for (rec.parents) |id| {
            const p = try mark(r, &map, id, width);
            p.hidden = p.hidden or common or m.hidden;
            for (p.bits, m.bits) |*x, y| x.* |= y;
        }
    }
    var result: std.ArrayList(Oid) = .empty;
    if (mode == .independent) {
        for (ids) |id| {
            const m = map.getPtr(id).?;
            if (!m.hidden) try result.append(a, id);
            m.hidden = true;
        }
    } else {
        // Equal dates retain reverse discovery order.
        std.mem.reverse(*const log.Record, candidates.items);
        std.mem.sort(*const log.Record, candidates.items, {}, newer);
        for (candidates.items) |rec| try result.append(a, rec.oid);
    }
    return result.items;
}

pub fn resolve(r: *const Repo, name: Str) !Oid {
    return refs.peel(r, try refs.resolve(r, name, null), .commit);
}

pub fn run(ctx: *Ctx, args: []const [:0]const u8) !void {
    const r = ctx.openRepo();
    const usage = "git merge-base [-a | --all] <commit> <commit>...";
    var mode: Mode = .normal;
    var all = false;
    var ids: std.ArrayList(Oid) = .empty;
    var first: Str = "";
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--")) continue;
        if (std.mem.eql(u8, arg, "--all") or std.mem.eql(u8, arg, "-a")) {
            all = true;
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') {
            if (mode != .normal) ctx.usage(usage);
            mode = if (std.mem.eql(u8, arg, "--is-ancestor")) .ancestor else if (std.mem.eql(u8, arg, "--octopus")) .octopus else if (std.mem.eql(u8, arg, "--independent")) .independent else if (std.mem.eql(u8, arg, "--fork-point")) .fork else ctx.usage(usage);
            continue;
        }
        if (ids.items.len == 0) first = arg;
        try ids.append(ctx.gpa, resolve(&r, arg) catch ctx.die("Not a valid object name {s}", .{arg}));
    }
    const n = ids.items.len;
    if (n == 0 or (mode == .normal and n < 2) or (mode == .ancestor and n != 2) or (mode == .fork and n > 2) or (all and mode != .normal and mode != .octopus)) ctx.usage(usage);
    if (mode == .fork) {
        var store = refs.Store{ .repo = &r };
        const ref = store.lookup(first) orelse ctx.die("No such ref: '{s}'", .{first});
        ids.items[0] = if (n == 2) ids.items[1] else try resolve(&r, "HEAD");
        ids.items.len = 1;
        try ids.append(ctx.gpa, ref.oid);
        const data = r.commonDir().readFileAlloc(ctx.io, store.fmt("logs/{s}", .{ref.name}), ctx.gpa, .unlimited) catch |e| if (e == error.FileNotFound) "" else return e;
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            for (0..2) |_| {
                const id = Oid.parseHex(r.algo, fields.next() orelse break) catch continue;
                _ = log.Record.read(&r, id) catch continue;
                try ids.append(ctx.gpa, id);
            }
        }
    }
    const result = bases(&r, ids.items, mode) catch |e| ctx.die("merge-base: {t}", .{e});
    if (result.len == 0) ctx.exit(1);
    if (mode == .ancestor) ctx.exit(@intFromBool(!result[0].eql(ids.items[0])));
    if (mode == .fork) {
        if (result.len != 1) ctx.exit(1);
        for (ids.items[1..]) |id| {
            if (id.eql(result[0])) break;
        } else ctx.exit(1);
    }
    for (result) |id| {
        var buf: [64]u8 = undefined;
        try ctx.out.print("{s}\n", .{id.hex(&buf)});
        if (!all and mode != .independent) break;
    }
}

const merge = @import("merge.zig");
const State = @import("cmd_index.zig").State;
pub const Ancestor = struct {
    tree: @import("index.zig").Index,
    label: Str,
};

/// Fold best common ancestors from oldest to newest. The parents of the
/// accumulated virtual commit are represented by the suffix of ids already
/// folded, so no synthetic commit or ref needs to be written. Inner conflicts
/// become ordinary blobs in the next ancestor, with wider conflict markers.
pub fn virtualBase(s: *State, ids: []const Oid) !Ancestor {
    var scratch = s.*;
    return fold(&scratch, ids, 0);
}

fn fold(s: *State, ids: []const Oid, depth: usize) anyerror!Ancestor {
    if (ids.len == 0) return .{ .tree = .{}, .label = "empty tree" };
    var i = ids.len - 1;
    var acc = try merge.tree(s, ids[i]);
    if (i == 0) return .{ .tree = acc, .label = @import("checkout_branch.zig").short(s, ids[i]) };
    if (depth >= 64) return error.TooDeep;
    while (i != 0) {
        i -= 1;
        // With two real commits, preserve left/right discovery order on date ties.
        // A virtual left side is the union of the histories in the suffix.
        const common = if (i + 2 == ids.len) try bases(s.repo, &.{ ids[i + 1], ids[i] }, .normal) else try bases(s.repo, ids[i..], .normal);
        const orig = try fold(s, common, depth + 1);
        var silent: merge.Notices = .empty;
        _ = try merge.applyFull(s, null, orig.tree, acc, try merge.tree(s, ids[i]), .{
            "Temporary merge branch 1", orig.label, "Temporary merge branch 2",
        }, .{ .notices = &silent, .depth = depth + 1 });
        acc = s.idx;
    }
    return .{ .tree = acc, .label = "merged common ancestors" };
}
