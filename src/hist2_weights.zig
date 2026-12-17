//! Number of testable ancestors including the candidate. A chain adds
//! one to the parent's weight. At joins we count shared ancestry once.
const std = @import("std");
const log = @import("log.zig");
const Oid = @import("object.zig").Oid;
const Args = @import("cmd_hist2.zig").Args;
const Filter = @import("history_filter.zig").Filter;
const Repo = @import("repo.zig").Repo;
const Candidate = struct {
    id: Oid,
    weight: usize,
    distance: usize,
    merge: bool,
    fn less(_: void, x: Candidate, y: Candidate) bool {
        if (x.distance != y.distance) return x.distance > y.distance;
        return std.mem.lessThan(u8, x.id.bytes(), y.id.bytes());
    }
};
pub const Choice = struct {
    id: Oid,
    total: usize,
    remaining: usize,
    steps: usize,
    possible: []const Candidate = &.{},
};
pub fn contains(list: []const Oid, id: Oid) bool {
    for (list) |item| if (item.eql(id)) return true;
    return false;
}
const Node = struct {
    parents: []const Oid,
    weight: usize,
    selected: bool,
    visit: usize = 0,
};

pub fn choose(r: *const Repo, bad: Oid, good: []const Oid, skip: []const Oid, first: bool, paths: Args) !?Choice {
    const a = r.gpa;
    var walk = log.Walker{ .repo = r };
    try walk.include(bad);
    for (good) |id| try walk.exclude(id);
    const filter = Filter{ .paths = paths };
    var graph: std.AutoHashMapUnmanaged(Oid, Node) = .empty;
    var list: std.ArrayList(Candidate) = .empty;
    var stack: std.ArrayList(Oid) = .empty;
    for (try walk.walk(.{ .first_parent = first, .order = .date, .reverse = true }), 1..) |rec, serial| {
        var parents = if (first and rec.parents.len > 1) rec.parents[0..1] else rec.parents;
        var selected = true;
        if (paths.len > 0) {
            if (parents.len == 0) selected = !try filter.same(r, rec.tree, null);
            for (parents, 0..) |id, k| {
                if (try filter.same(r, rec.tree, (try log.Record.read(r, id)).tree)) {
                    selected = false;
                    parents = parents[k..][0..1];
                    break;
                }
            }
        }
        var weight: usize = @intFromBool(selected);
        var n: usize = 0;
        for (parents) |id| if (graph.get(id)) |p| {
            n += 1;
            if (n == 1) weight += p.weight;
        };
        if (n > 1) {
            weight = @intFromBool(selected);
            try stack.appendSlice(a, parents);
            while (stack.pop()) |id| {
                const node = graph.getPtr(id) orelse continue;
                if (node.visit == serial) continue;
                node.visit = serial;
                weight += @intFromBool(node.selected);
                try stack.appendSlice(a, node.parents);
            }
        }
        try graph.put(a, rec.oid, .{ .parents = parents, .selected = selected, .weight = weight });
        if (selected) try list.append(a, .{ .id = rec.oid, .weight = weight, .distance = 0, .merge = n > 1 });
    }
    const count = list.items.len;
    if (count == 0) return null;
    var best: usize = 0;
    for (list.items, 0..) |*item, i| {
        item.distance = @min(item.weight, count - item.weight);
        const current = list.items[best];
        if (item.distance > current.distance or (item.distance == current.distance and item.distance * 2 + 1 >= count and
            ((item.merge and !current.merge) or (current.weight == 1 and item.weight > 1)))) best = i;
    }
    var chosen = list.items[best];
    var possible: []const Candidate = &.{};
    if (skip.len != 0 and count > 1) {
        std.mem.sort(Candidate, list.items, {}, Candidate.less);
        var available: std.ArrayList(Candidate) = .empty;
        for (list.items) |item| if (!contains(skip, item.id)) try available.append(a, item);
        const len = available.items.len;
        if (len == 0 or (len == 1 and available.items[0].id.eql(bad))) {
            possible = list.items;
        } else {
            var rank: usize = 0;
            if (contains(skip, list.items[0].id)) {
                // Spread retries away from a skipped region, reproducibly.
                const random = ((len *% 1103515245 +% 12345) >> 16) & 32767;
                rank = (len * random / 32768) * std.math.sqrt(random) / 181;
                if (rank > 0 and available.items[rank].id.eql(bad)) rank -= 1;
            }
            chosen = available.items[rank];
        }
    }
    const power = std.math.log2_int(usize, count);
    const steps = if (count < 3) 0 else if (count >= (@as(usize, 3) << (power - 1))) power else power - 1;
    return .{ .id = chosen.id, .total = count, .remaining = count -| (if (skip.len == 0) chosen.weight + 1 else list.items[0].weight + 1), .steps = steps, .possible = possible };
}
