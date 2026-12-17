//! Direct-mapped slots bound metadata even for empty bases. The caller
//! owns its result independently of cache replacement.
const std = @import("std");
const o = @import("object.zig");
const a = std.heap.smp_allocator;
const Slot = struct { offset: u64, obj: o.Object };
pub const Cache = struct {
    slots: [256]?Slot = @splat(null),
    sum: ?o.Oid = null,
    limit: usize = 96 << 20,
    used: usize = 0,

    pub fn clear(c: *Cache) void {
        for (&c.slots) |*slot| if (slot.*) |s| {
            s.obj.deinit(a);
            slot.* = null;
        };
        c.used = 0;
    }
    fn at(c: *Cache, pos: u64) *?Slot {
        return &c.slots[@as(u8, @truncate(pos ^ (pos >> 8)))];
    }
    pub fn get(c: *Cache, pos: u64) !?o.Object {
        const s = c.at(pos).* orelse return null;
        if (s.offset != pos) return null;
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
        slot.* = .{ .offset = pos, .obj = .{ .kind = obj.kind, .data = try a.dupe(u8, obj.data) } };
        c.used += obj.data.len;
    }
};
