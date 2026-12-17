//! Identify matching runs for patience and histogram comparisons. Line
//! coordinates are local to a subproblem. Empty output requests Myers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Lines = []const []const u8;
const Point = [2]usize;
pub const Run = struct { start: Point, len: usize };

const Entry = struct {
    count: usize = 0,
    head: usize = 0,
    other: ?usize = null,
    duplicate: bool = false,
};

pub fn patience(a: Allocator, x: Lines, y: Lines) ![]const Run {
    var entries: std.StringHashMapUnmanaged(Entry) = .empty;
    for (x) |line| {
        const item = try entries.getOrPut(a, line);
        if (!item.found_existing) item.value_ptr.* = .{};
        item.value_ptr.count += 1;
    }
    for (y, 0..) |line, j| {
        const e = entries.getPtr(line) orelse continue;
        if (e.other != null) e.duplicate = true;
        e.other = j;
    }
    // Pile tops are the smallest possible final y for each chain length.
    // Links between piles let us reconstruct the winning chain backwards.
    const Link = struct { point: Point, prior: ?usize };
    var links: std.ArrayList(Link) = .empty;
    var tops: std.ArrayList(usize) = .empty;
    for (x, 0..) |line, i| {
        const e = entries.get(line).?;
        if (e.count != 1 or e.duplicate) continue;
        const j = e.other orelse continue;
        var lo: usize = 0;
        var hi = tops.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (links.items[tops.items[mid]].point[1] < j) lo = mid + 1 else hi = mid;
        }
        const pos = links.items.len;
        try links.append(a, .{ .point = .{ i, j }, .prior = if (lo == 0) null else tops.items[lo - 1] });
        if (lo == tops.items.len) try tops.append(a, pos) else tops.items[lo] = pos;
    }
    const result = try a.alloc(Run, tops.items.len);
    var p = tops.getLastOrNull();
    var n = result.len;
    while (p) |k| {
        n -= 1;
        result[n] = .{ .start = links.items[k].point, .len = 1 };
        p = links.items[k].prior;
    }
    return result;
}

pub fn histogram(a: Allocator, x: Lines, y: Lines) ![]const Run {
    const next = try a.alloc(usize, x.len);
    var entries: std.StringHashMapUnmanaged(Entry) = .empty;
    for (0..x.len) |back| {
        const i = x.len - back - 1;
        const item = try entries.getOrPut(a, x[i]);
        if (!item.found_existing) item.value_ptr.* = .{ .head = x.len };
        const e = item.value_ptr;
        next[i] = e.head;
        e.head = i;
        e.count += 1;
    }
    var best = Run{ .start = .{ 0, 0 }, .len = 0 };
    var rarity: usize = 65;
    var scan: usize = 0;
    while (scan < y.len) {
        const j = scan;
        scan += 1;
        const e = entries.get(y[j]) orelse continue;
        if (e.count > rarity) continue;
        var i = e.head;
        while (i < x.len) {
            var freq = e.count;
            var left: usize = 0;
            while (left < @min(i, j) and std.mem.eql(u8, x[i - left - 1], y[j - left - 1])) {
                left += 1;
                freq = @min(freq, entries.get(x[i - left]).?.count);
            }
            var right: usize = 1;
            while (right < @min(x.len - i, y.len - j) and std.mem.eql(u8, x[i + right], y[j + right])) : (right += 1)
                freq = @min(freq, entries.get(x[i + right]).?.count);
            if (freq < rarity or left + right > best.len) {
                best = .{ .start = .{ i - left, j - left }, .len = left + right };
                rarity = freq;
            }
            scan = @max(scan, j + right);
            const stop = i + right;
            while (i < stop) i = next[i];
        }
    }
    if (rarity > 64) return &.{};
    const result = try a.alloc(Run, 1);
    result[0] = best;
    return result;
}
