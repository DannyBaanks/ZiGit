//! Keep one parsed pack index per repository, including for negative lookups
//! (e.g. add). Its lifetime is independent of the decoded pack arena.
const std = @import("std");
const index = @import("pack_index.zig");
const pack = @import("pack.zig");
const o = @import("object.zig");
const Str = []const u8;

pub const Cache = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    saved: ?struct { name: Str, stat: std.Io.File.Stat, idx: index.Index } = null,

    pub fn load(c: *Cache, dir: std.Io.Dir, io: std.Io, name: Str, algo: o.Algo) !index.Index {
        const st = try dir.statFile(io, name, .{});
        if (c.saved) |s| {
            if (std.mem.eql(u8, name, s.name) and st.inode == s.stat.inode and st.size == s.stat.size and
                st.mtime.nanoseconds == s.stat.mtime.nanoseconds and st.ctime.nanoseconds == s.stat.ctime.nanoseconds)
                return s.idx;
        }
        c.saved = null;
        _ = c.arena.reset(.free_all);
        const a = c.arena.allocator();
        const bytes = try dir.readFileAlloc(io, name, a, .limited(pack.limit));
        const idx = try index.parse(a, algo, bytes);
        c.saved = .{ .name = try a.dupe(u8, name), .stat = st, .idx = idx };
        return idx;
    }
};

/// Index parsing checks strict byte order. Lowercase hex preserves that
/// order even for odd-length prefixes. The caller checks for ambiguity.
pub fn lowerBound(rows: []const index.Row, key: Str) usize {
    var lo: usize = 0;
    var hi = rows.len;
    var buf: [64]u8 = undefined;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.lessThan(u8, rows[mid].id.hex(&buf), key)) lo = mid + 1 else hi = mid;
    }
    return lo;
}
