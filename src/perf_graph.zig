//! Unfiltered reachability counts need only the parent positions. Keep
//! ordinary revision walking as the fallback for a partial or unusable graph.
const std = @import("std");
const graph = @import("export_graph.zig");
const Ctx = @import("main.zig").Ctx;
const Walker = @import("log.zig").Walker;

fn word(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .big);
}

pub fn count(ctx: *Ctx, walk: *const Walker) !usize {
    const r = walk.repo;
    if (r.replacements.count() != 0) return error.Replaced;
    const dir = r.commonDir();
    for ([_][]const u8{ "shallow", "info/grafts" }) |path| {
        if (dir.access(ctx.io, path, .{})) |_| return error.Modified else |e| if (e != error.FileNotFound) return e;
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try dir.readFileAlloc(ctx.io, "objects/info/commit-graph", a, .limited(128 << 20));
    _ = try @import("pack.zig").checked(r.algo, raw);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var quiet = ctx.*;
    quiet.err = &discard.writer;
    const chunks = try graph.parse(&quiet, r, raw);
    const h = r.algo.len();
    const n = chunks.OIDL.len / h;
    const seen = try a.alloc(bool, n);
    @memset(seen, false);
    var pending: std.ArrayList(usize) = .empty;
    for (walk.tips.items) |tip| {
        const key = tip.record.oid.bytes();
        var lo: usize = 0;
        var hi = n;
        while (lo < hi) {
            const m = lo + (hi - lo) / 2;
            if (std.mem.lessThan(u8, chunks.OIDL[m * h ..][0..h], key)) lo = m + 1 else hi = m;
        }
        if (lo == n or !std.mem.eql(u8, chunks.OIDL[lo * h ..][0..h], key)) return error.Partial;
        try pending.append(a, lo);
    }
    var total: usize = 0;
    while (pending.pop()) |i| {
        if (seen[i]) continue;
        seen[i] = true;
        total += 1;
        const at = i * (h + 16) + h;
        const generation = word(chunks.CDAT, at + 8) >> 2;
        var highest: u32 = 0;
        for (0..2) |k| {
            const p = word(chunks.CDAT, at + k * 4);
            if (p == 0x70000000) continue;
            // Includes octopus EDGE references, handled by the normal walker.
            if (p >= n) return error.BadParent;
            highest = @max(highest, word(chunks.CDAT, p * (h + 16) + h + 8) >> 2);
            if (!seen[p]) try pending.append(a, p);
        }
        if (generation != highest + 1) return error.BadGeneration;
    }
    return total;
}
