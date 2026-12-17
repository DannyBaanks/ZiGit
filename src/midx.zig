//! Version 1 multi-pack index. Keep only borrowed chunk slices and pack
//! basenames in the reader. Pack offsets are always checked against the idx.
const std = @import("std");
const mem = std.mem;
const pack = @import("pack.zig");
const o = @import("object.zig");
const Str = []const u8;
const A = mem.Allocator;
const Writer = std.Io.Writer.Allocating;
pub const file = "multi-pack-index";
const tags = [_]Str{ "PNAM", "OIDF", "OIDL", "OOFF", "LOFF" };
fn word(s: Str, pos: usize) u32 {
    return mem.readInt(u32, s[pos..][0..4], .big);
}
fn version(algo: o.Algo) u8 {
    return if (algo == .sha1) 1 else 2;
}
pub const Entry = struct {
    id: o.Oid,
    pack_id: usize,
    offset: u64,
    pub fn less(_: void, x: Entry, y: Entry) bool {
        return mem.lessThan(u8, x.id.bytes(), y.id.bytes());
    }
};

pub const View = struct {
    names: []Str,
    ids: Str,
    offsets: Str,
    large: Str,
    algo: o.Algo,

    pub fn len(v: View) usize {
        return v.offsets.len / 8;
    }
    pub fn entry(v: View, i: usize) Entry {
        const low = word(v.offsets, i * 8 + 4);
        const pos = @as(usize, low & 0x7fffffff) * 8;
        return .{ .id = o.Oid.fromBytes(v.algo, v.ids[i * v.algo.len() ..]), .pack_id = word(v.offsets, i * 8), .offset = if (v.large.len != 0 and low >= 1 << 31) mem.readInt(u64, v.large[pos..][0..8], .big) else low };
    }
    pub fn find(v: View, id: o.Oid) ?Entry {
        var lo: usize = 0;
        var hi = v.len();
        while (lo < hi) {
            const mid = (hi + lo) / 2;
            const e = v.entry(mid);
            switch (mem.order(u8, e.id.bytes(), id.bytes())) {
                .lt => lo = mid + 1,
                .eq => return e,
                .gt => hi = mid,
            }
        }
        return null;
    }
};

pub fn parse(a: A, algo: o.Algo, raw: Str) !View {
    return structure(a, algo, try pack.checked(algo, raw));
}

/// Verification diagnoses individual chunks before reporting a bad trailer.
/// Mutators and ordinary readers always call parse first.
pub fn structure(a: A, algo: o.Algo, data: Str) !View {
    if (data.len < 12 or !mem.eql(u8, data[0..4], "MIDX")) return error.BadSignature;
    if (data[4] != 1 or data[7] != 0) return error.BadVersion;
    if (data[5] != version(algo)) return error.BadHash;
    const n: usize = data[6];
    const table = 24 + n * 12;
    if (data.len < table) return error.BadChunk;
    for (0..n) |i| if (word(data, 12 + i * 12) == 0) return error.EarlyEnd;
    if (word(data, table - 12) != 0) return error.BadTable;
    var chunks = [_]Str{""} ** tags.len;
    for (0..n) |i| {
        const p = 12 + i * 12;
        const start = mem.readInt(u64, data[p + 4 ..][0..8], .big);
        const end = mem.readInt(u64, data[p + 16 ..][0..8], .big);
        if (start < table or start > end or end > data.len) return error.BadChunk;
        for (tags, 0..) |tag, j| if (mem.eql(u8, tag, data[p..][0..4])) {
            if (chunks[j].len != 0) return error.DuplicateChunk;
            chunks[j] = data[@intCast(start)..@intCast(end)];
        };
    }
    const count: usize = word(data, 8);
    if (chunks[0].len == 0) return error.MissingNames;
    if (count == 0 or count > chunks[0].len / 5 or chunks[1].len != 1024) return error.BadPacks;
    const names = try a.alloc(Str, count);
    var rest = chunks[0];
    for (names, 0..) |*name, i| {
        const end = mem.indexOfScalar(u8, rest, 0) orelse return error.BadName;
        name.* = rest[0..end];
        if (end <= 4 or !mem.endsWith(u8, name.*, ".idx") or mem.indexOfAny(u8, name.*, "/\\") != null or
            (i > 0 and !mem.lessThan(u8, names[i - 1], name.*))) return error.BadName;
        rest = rest[end + 1 ..];
    }
    if (rest.len > 3 or !mem.allEqual(u8, rest, 0)) return error.BadPadding;
    const v: View = .{ .names = names, .ids = chunks[2], .offsets = chunks[3], .large = chunks[4], .algo = algo };
    const total: usize = word(chunks[1], 1020);
    if (total == 0 or total * algo.len() != v.ids.len or total * 8 != v.offsets.len or v.large.len % 8 != 0) return error.BadSize;
    var freq = [_]usize{0} ** 256;
    for (0..total) |i| {
        const low = word(v.offsets, i * 8 + 4);
        if (v.large.len != 0 and low >= 1 << 31 and (low & 0x7fffffff) >= v.large.len / 8) return error.BadOffset;
        const e = v.entry(i);
        if (e.pack_id >= count) return error.BadPackId;
        if (e.offset < 12) return error.BadOffset;
        if (i > 0 and !Entry.less({}, v.entry(i - 1), e)) return error.BadOrder;
        freq[e.id.raw[0]] += 1;
    }
    var sum: usize = 0;
    for (freq, 0..) |f, i| {
        sum += f;
        if (sum != word(chunks[1], 4 * i)) return error.BadFanout;
    }
    return v;
}

pub fn encode(a: A, algo: o.Algo, names: []const Str, entries: []const Entry) !Str {
    var parts = [_]Writer{.init(a)} ** tags.len;
    for (names) |name| try parts[0].writer.print("{s}\x00", .{name});
    while (parts[0].written().len % 4 != 0) try parts[0].writer.writeByte(0);
    var freq = [_]u32{0} ** 256;
    var large = false;
    for (entries) |e| {
        freq[e.id.raw[0]] += 1;
        large = large or e.offset > std.math.maxInt(u32);
    }
    var sum: u32 = 0;
    for (freq) |num| {
        sum += num;
        try parts[1].writer.writeInt(u32, sum, .big);
    }
    for (entries) |e| {
        try parts[2].writer.writeAll(e.id.bytes());
        try parts[3].writer.writeInt(u32, @intCast(e.pack_id), .big);
        if (large and e.offset >= 1 << 31) {
            try parts[3].writer.writeInt(u32, 0x80000000 | @as(u32, @intCast(parts[4].written().len / 8)), .big);
            try parts[4].writer.writeInt(u64, e.offset, .big);
        } else try parts[3].writer.writeInt(u32, @intCast(e.offset), .big);
    }
    var out: Writer = .init(a);
    const w = &out.writer;
    const n: usize = if (large) 5 else 4;
    try w.writeAll("MIDX");
    try w.writeAll(&.{ 1, version(algo), @intCast(n), 0 });
    try w.writeInt(u32, @intCast(names.len), .big);
    var pos: usize = 24 + n * 12;
    for (tags[0..n], 0..) |tag, i| {
        try w.writeAll(tag);
        try w.writeInt(u64, pos, .big);
        pos += parts[i].written().len;
    }
    try w.writeInt(u32, 0, .big);
    try w.writeInt(u64, pos, .big);
    for (&parts) |*p| try w.writeAll(p.written());
    try w.writeAll(pack.checksum(algo, out.written()).bytes());
    return out.written();
}

/// A hint only. A stale entry, corrupt MIDX or newly added pack falls
/// through to the ordinary search, including in alternate object stores.
pub const Cache = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    loaded: bool = false,
    view: ?View = null,
    pub fn hint(c: *Cache, repo: *const @import("repo.zig").Repo, dir: std.Io.Dir, id: o.Oid) ?Str {
        if (!c.loaded) {
            c.loaded = true;
            const raw = dir.readFileAlloc(repo.io, file, c.arena.allocator(), .limited(128 << 20)) catch return null;
            c.view = parse(c.arena.allocator(), repo.algo, raw) catch return null;
        }
        const v = c.view orelse return null;
        const e = v.find(id) orelse return null;
        return v.names[e.pack_id];
    }
};
