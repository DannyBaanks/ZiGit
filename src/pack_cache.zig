//! Direct-mapped slots bound metadata even for empty bases. The caller
//! owns its result independently of cache replacement.
const std = @import("std");
const o = @import("object.zig");
const a = std.heap.smp_allocator;
const Slot = struct { sum: ?o.Oid, offset: u64, obj: o.Object };
pub const Cache = struct {
    slots: [256]?Slot = @splat(null),
    sum: ?o.Oid = null,
    limit: usize = 96 << 20,
    used: usize = 0,
    inflate_window: ?[]u8 = null,

    // History walks run with a 128 KiB stack in the upstream suite.
    pub fn window(c: *Cache) ![]u8 {
        if (c.inflate_window == null) c.inflate_window = try a.alloc(u8, std.compress.flate.max_window_len);
        return c.inflate_window.?;
    }

    pub fn clear(c: *Cache) void {
        for (&c.slots) |*slot| if (slot.*) |s| {
            s.obj.deinit(a);
            slot.* = null;
        };
        if (c.inflate_window) |buf| a.free(buf);
        c.inflate_window = null;
        c.used = 0;
    }
    fn at(c: *Cache, pos: u64) *?Slot {
        const salt = if (c.sum) |id| id.raw[0] else 0;
        return &c.slots[salt ^ @as(u8, @truncate(pos ^ (pos >> 8)))];
    }
    pub fn get(c: *Cache, pos: u64) !?o.Object {
        const s = c.at(pos).* orelse return null;
        if (s.offset != pos or !std.meta.eql(s.sum, c.sum)) return null;
        return .{ .kind = s.obj.kind, .data = try a.dupe(u8, s.obj.data) };
    }
    pub fn put(c: *Cache, pos: u64, obj: o.Object) !void {
        if (obj.data.len > c.limit) return;
        const slot = c.at(pos);
        if (slot.*) |s| {
            c.used -= s.obj.data.len;
            s.obj.deinit(a);
            slot.* = null;
        }
        if (obj.data.len > c.limit - c.used) c.clear();
        slot.* = .{ .sum = c.sum, .offset = pos, .obj = .{ .kind = obj.kind, .data = try a.dupe(u8, obj.data) } };
        c.used += obj.data.len;
    }
};
