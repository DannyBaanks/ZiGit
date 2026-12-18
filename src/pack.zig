//! Metadata for verified packs. Payloads are fetched by offset.
const std = @import("std");
const o = @import("object.zig");
const Source = @import("pack_stream.zig").Source;
const A = std.mem.Allocator;
const Str = []const u8;
pub const max_depth = 128;
pub const Entry = struct {
    offset: usize,
    length: usize = 0,
    crc: u32 = 0,
    size: usize,
    base_id: ?o.Oid = null,
    base_pos: ?usize = null,
    depth: usize = 0,
    kind: o.Kind = undefined,
    id: o.Oid = undefined,
    resolved: bool = false,
};
pub const Pack = struct {
    sum: o.Oid,
    entries: []Entry,
    by_id: std.AutoHashMapUnmanaged(o.Oid, usize) = .empty,

    source: Source,
    pub fn offsetOf(p: *const Pack, id: o.Oid) !u64 {
        return p.entries[p.by_id.get(id) orelse return error.MissingBase].offset;
    }
    pub fn read(p: *const Pack, cache: *@import("pack_cache.zig").Cache, i: usize) !o.Object {
        if (cache.sum == null or !cache.sum.?.eql(p.sum)) {
            cache.clear();
            cache.sum = p.sum;
        }
        return p.source.resolve(cache, p, p.entries[i].offset);
    }
    pub fn record(p: *Pack, a: A, i: usize, kind: o.Kind, id: o.Oid) !void {
        const e = &p.entries[i];
        e.kind = kind;
        e.id = id;
        e.resolved = true;
        if ((try p.by_id.getOrPut(a, e.id)).found_existing) return error.Duplicate;
        p.by_id.getPtr(e.id).?.* = i;
    }
};

pub fn checksum(algo: o.Algo, data: Str) o.Oid {
    return o.hashWithHeader(algo, "", data);
}

pub fn checked(algo: o.Algo, data: Str) !Str {
    if (data.len < algo.len()) return error.Truncated;
    const body = data[0 .. data.len - algo.len()];
    if (!std.mem.eql(u8, checksum(algo, body).bytes(), data[body.len..])) return error.Checksum;
    return body;
}

pub fn distance(r: *std.Io.Reader, at: usize) !usize {
    var b = try r.takeByte();
    var n: usize = b & 127;
    while (b >= 128) {
        if (n >= at or n >= std.math.maxInt(usize) >> 7) return error.BadOffset;
        b = try r.takeByte();
        n = (n + 1) * 128 + (b & 127);
    }
    if (n == 0 or n > at) return error.BadOffset;
    return at - n;
}

pub fn decode(a: A, algo: o.Algo, data: Str) !Pack {
    const src: Source = .{ .io = undefined, .file = undefined, .algo = algo, .bytes = data };
    return src.scan(a, 0);
}

test "valid checksums cannot hide oversized entries, cycles or invalid offsets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Str, anyerror }{
        .{ "\xb0\x80\x80\x80\x09" ++ "\x00" ** 8, error.ReadFailed },
        .{ "\x61\x00" ++ "\x00" ** 8, error.BadOffset },
        .{ "\x61\x7f" ++ "\x00" ** 8, error.BadOffset },
        .{ "\x61\x01" ++ "\x00" ** 8, error.BadOffset },
        .{ "\x70" ++ "\x00" ** 20 ++ "\x78\x9c\x03\x00\x00\x00\x00\x01", error.MissingBase },
    }) |case| {
        const body = try std.mem.concat(a, u8, &.{ "PACK\x00\x00\x00\x03\x00\x00\x00\x01", case[0] });
        const bytes = try std.mem.concat(a, u8, &.{ body, checksum(.sha1, body).bytes() });
        try std.testing.expectError(case[1], decode(a, .sha1, bytes));
    }
}

test "chain limit is enforced even for tiny OFS deltas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(a, "PACK\x00\x00\x00\x02\x00\x00\x00\x82");
    var previous = bytes.items.len;
    try bytes.append(a, 0x31);
    try bytes.appendSlice(a, try o.deflateWithHeader(a, "", "\x00"));
    for (1..max_depth + 2) |i| {
        const distance_back = bytes.items.len - previous;
        previous = bytes.items.len;
        try bytes.appendSlice(a, &.{ 0x64, @intCast(distance_back) });
        try bytes.appendSlice(a, try o.deflateWithHeader(a, "", &.{ 1, 1, 1, @intCast(i) }));
    }
    const sum = checksum(.sha1, bytes.items);
    try bytes.appendSlice(a, sum.bytes());
    try std.testing.expectError(error.TooDeep, decode(a, .sha1, bytes.items));
}

test {
    _ = @import("pack_bitmap.zig");
    _ = @import("pack_cruft.zig");
}
