//! Repository-local pack indexes. The arena also owns the validated fanout
//! bytes. Reset in bulk so failed loads and file replacement cannot accumulate.
const std = @import("std");
const index = @import("pack_index.zig");
const o = @import("object.zig");
const Str = []const u8;
const Saved = struct { name: Str, stat: std.Io.File.Stat, idx: index.Index };

pub const Cache = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    saved: std.ArrayList(Saved) = .empty,

    fn reset(c: *Cache) void {
        c.saved = .empty;
        _ = c.arena.reset(.free_all);
    }

    pub fn load(c: *Cache, dir: std.Io.Dir, io: std.Io, name: Str, algo: o.Algo) !index.Index {
        const st = try dir.statFile(io, name, .{});
        for (c.saved.items) |s| {
            if (!std.mem.eql(u8, name, s.name)) continue;
            if (st.inode == s.stat.inode and st.size == s.stat.size and
                st.mtime.nanoseconds == s.stat.mtime.nanoseconds and st.ctime.nanoseconds == s.stat.ctime.nanoseconds)
                return s.idx;
            c.reset();
            break;
        }
        // Allow one oversized index, as before. A v1 row takes at least
        // 24 bytes on disk. Reserve room for both file and decoded rows.
        if (c.saved.items.len >= 64 or c.arena.queryCapacity() +| st.size *| 4 > 32 << 20) c.reset();
        errdefer c.reset();
        const a = c.arena.allocator();
        const bytes = try dir.readFileAlloc(io, name, a, .unlimited);
        const idx = try index.parse(a, algo, bytes);
        try c.saved.append(a, .{ .name = try a.dupe(u8, name), .stat = st, .idx = idx });
        return idx;
    }
};
