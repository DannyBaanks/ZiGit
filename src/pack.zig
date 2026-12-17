//! Bounded, arena-owned pack decoder. Resolved entries double as the base cache.
const std = @import("std");
const o = @import("object.zig");
const delta = @import("delta.zig");
const Inflate = @import("vendor/flate/Decompress.zig");
const A = std.mem.Allocator;
const Str = []const u8;
pub const limit = 256 << 20;
pub const max_entries = 500_000;
pub const max_depth = 128;
pub const Entry = struct {
    offset: usize,
    length: usize,
    crc: u32,
    raw: []u8,
    base_id: ?o.Oid = null,
    base_pos: ?usize = null,
    depth: usize = 0,
    obj: o.Object = undefined,
    id: o.Oid = undefined,
    resolved: bool = false,
};
pub const Pack = struct {
    sum: o.Oid,
    entries: []Entry,
    by_id: std.AutoHashMapUnmanaged(o.Oid, usize) = .empty,

    fn record(p: *Pack, a: A, i: usize, obj: o.Object) !void {
        const e = &p.entries[i];
        e.obj = obj;
        e.id = o.hash(p.sum.algo, obj.kind, obj.data);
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
    if (data.len > limit) return error.TooLarge;
    const body = try checked(algo, data);
    var r = std.Io.Reader.fixed(body);
    if (!std.mem.eql(u8, try r.take(4), "PACK")) return error.BadMagic;
    switch (try r.takeInt(u32, .big)) {
        2, 3 => {},
        else => return error.BadVersion,
    }
    const count = try r.takeInt(u32, .big);
    if (count > max_entries or count > r.bufferedLen() / 9) return error.BadCount;
    var p: Pack = .{ .sum = o.Oid.fromBytes(algo, data[body.len..]), .entries = try a.alloc(Entry, count) };
    var positions: std.AutoHashMapUnmanaged(usize, usize) = .empty;
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var budget: usize = limit;
    for (p.entries, 0..) |*e, i| {
        const at = r.seek;
        const b = try r.takeByte();
        const kind = (b >> 4) & 7;
        const n = if (b < 128) b & 15 else try delta.size(&r, b & 15, 4);
        if (n > budget) return error.TooLarge;
        budget -= n;
        e.* = .{ .offset = at, .length = 0, .crc = 0, .raw = undefined };
        switch (kind) {
            1...4 => {},
            6 => e.base_pos = positions.get(try distance(&r, at)) orelse return error.BadOffset,
            7 => e.base_id = o.Oid.fromBytes(algo, try r.take(algo.len())),
            else => return error.BadType,
        }
        try positions.put(a, at, i);
        var d = Inflate.init(&r, .zlib, window);
        var bytes: std.ArrayList(u8) = .empty;
        try d.reader.appendRemaining(a, &bytes, .limited(n + 1));
        if (bytes.items.len != n or std.hash.Adler32.hash(bytes.items) != d.container_metadata.zlib.adler) return error.BadStream;
        e.raw = bytes.items;
        e.length = r.seek - at;
        e.crc = std.hash.Crc32.hash(body[at..r.seek]);
        if (kind <= 4) try p.record(a, i, .{ .kind = switch (kind) {
            1 => .commit,
            2 => .tree,
            3 => .blob,
            4 => .tag,
            else => unreachable,
        }, .data = e.raw });
    }
    if (r.bufferedLen() != 0) return error.TrailingData;
    // A REF_DELTA may precede its base. Each pass resolves at least one
    // generation or detects a cycle/missing base without recursion.
    for (0..max_depth + 1) |_| {
        if (p.by_id.count() == count) return p;
        const before = p.by_id.count();
        for (p.entries, 0..) |*e, i| {
            if (e.resolved) continue;
            const j = e.base_pos orelse p.by_id.get(e.base_id.?) orelse continue;
            const base = p.entries[j];
            if (!base.resolved) continue;
            e.depth = base.depth + 1;
            if (e.depth > max_depth) return error.TooDeep;
            e.base_id = base.id;
            const result = try delta.apply(a, base.obj.data, e.raw, budget);
            budget -= result.len;
            try p.record(a, i, .{ .kind = base.obj.kind, .data = result });
        }
        if (before == p.by_id.count()) return error.MissingBase;
    }
    return error.TooDeep;
}

test "valid checksums cannot hide oversized entries, cycles or invalid offsets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Str, anyerror }{
        .{ "\xb0\x80\x80\x80\x09" ++ "\x00" ** 8, error.TooLarge },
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
