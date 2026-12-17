//! Pack indexes, distinct from the DIRC staging index.
const std = @import("std");
const o = @import("object.zig");
const pack = @import("pack.zig");
const A = std.mem.Allocator;
const Str = []const u8;
pub const Row = struct {
    id: o.Oid,
    offset: u64,
    crc: ?u32,
    fn less(_: void, x: Row, y: Row) bool {
        return std.mem.lessThan(u8, x.id.bytes(), y.id.bytes());
    }
};
pub const Index = struct {
    rows: []Row,
    sum: o.Oid,
    fanout: *const [1024]u8,

    pub fn lowerBound(idx: Index, id: o.Oid) usize {
        const at = @as(usize, id.raw[0]) * 4;
        var lo: usize = if (at == 0) 0 else word(idx.fanout, at - 4);
        var hi: usize = word(idx.fanout, at);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.lessThan(u8, idx.rows[mid].id.bytes(), id.bytes())) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub fn offsetOf(idx: Index, id: o.Oid) !u64 {
        const at = idx.lowerBound(id);
        if (at == idx.rows.len or !idx.rows[at].id.eql(id)) return error.MissingBase;
        return idx.rows[at].offset;
    }
    pub fn verify(idx: Index, p: pack.Pack) !void {
        if (!idx.sum.eql(p.sum) or idx.rows.len != p.entries.len) return error.BadIndex;
        for (idx.rows) |row| {
            const e = p.entries[p.by_id.get(row.id) orelse return error.BadIndex];
            if (row.offset != e.offset or (row.crc orelse e.crc) != e.crc) return error.BadIndex;
        }
    }
};
fn word(data: Str, i: usize) u32 {
    return std.mem.readInt(u32, data[i..][0..4], .big);
}
pub fn parse(a: A, algo: o.Algo, data: Str) !Index {
    const body = try pack.checked(algo, data);
    const h = algo.len();
    const v2 = std.mem.startsWith(u8, body, "\xfftOc");
    const start: usize = if (v2) 8 else 0;
    if (body.len < start + 1024 + h or (v2 and word(body, 4) != 2)) return error.BadIndex;
    const fan = body[start..][0..1024];
    const n: usize = word(fan, 1020);
    const tab = body[start + 1024 .. body.len - h];
    const end = n * (h + @as(usize, if (v2) 8 else 4));
    if (tab.len < end or (!v2 and tab.len != end)) return error.BadIndex;
    const rows = try a.alloc(Row, n);
    var counts = [_]usize{0} ** 256;
    var large: usize = 0;
    for (rows, 0..) |*row, i| {
        const pos = i * (h + 4);
        const id = o.Oid.fromBytes(algo, tab[if (v2) i * h else pos + 4..]);
        counts[id.raw[0]] += 1;
        const low = word(tab, if (v2) n * (h + 4) + 4 * i else pos);
        var offset: u64 = low;
        if (v2 and low >= 1 << 31) {
            const j: usize = low & 0x7fffffff;
            if (j != (large) or j >= (tab.len - end) / 8) return error.BadOffset;
            offset = std.mem.readInt(u64, tab[end + 8 * j ..][0..8], .big);
            large += 1;
        }
        if (offset < 12) return error.BadOffset;
        row.* = .{ .id = id, .offset = offset, .crc = if (v2) word(tab, n * h + 4 * i) else null };
        if (i > 0 and !Row.less({}, rows[i - 1], row.*)) return error.BadOrder;
    }
    if (end + 8 * large != tab.len) return error.BadOffset;
    var total: usize = 0;
    for (counts, 0..) |c, i| {
        total += c;
        if (word(fan, 4 * i) != total) return error.BadFanout;
    }
    return .{ .fanout = fan, .rows = rows, .sum = o.Oid.fromBytes(algo, body[body.len - h ..]) };
}
pub const Format = struct { version: u8 = 2, threshold: u32 = 0x7fffffff };
pub const Files = struct { idx: Str, rev: Str };
pub fn build(a: A, p: pack.Pack, fmt: Format) !Files {
    const rows = try a.alloc(Row, p.entries.len);
    var counts = [_]u32{0} ** 256;
    for (rows, p.entries) |*row, e| {
        row.* = .{ .id = e.id, .offset = e.offset, .crc = e.crc };
        counts[e.id.raw[0]] += 1;
    }
    std.mem.sort(Row, rows, {}, Row.less);
    var idx = std.Io.Writer.Allocating.init(a);
    var rev = std.Io.Writer.Allocating.init(a);
    const w = &idx.writer;
    const v = &rev.writer;
    try v.writeAll("RIDX");
    try v.writeInt(u32, 1, .big);
    try v.writeInt(u32, if (p.sum.algo == .sha1) 1 else 2, .big);
    const order = try a.alloc(u32, rows.len);
    if (fmt.version == 2) try w.writeAll("\xfftOc\x00\x00\x00\x02");
    var total: u32 = 0;
    for (counts) |c| {
        total += c;
        try w.writeInt(u32, total, .big);
    }
    for (rows, 0..) |row, i| {
        order[p.by_id.get(row.id).?] = @intCast(i);
        if (fmt.version == 1 and row.offset > std.math.maxInt(u32)) return error.BadOffset;
        if (fmt.version == 1) try w.writeInt(u32, @intCast(row.offset), .big);
        try w.writeAll(row.id.bytes());
    }
    if (fmt.version == 2) {
        for (rows) |row| try w.writeInt(u32, row.crc.?, .big);
        var large: u32 = 0;
        for (rows) |row| {
            if (row.offset > fmt.threshold) {
                try w.writeInt(u32, 0x80000000 | large, .big);
                large += 1;
            } else try w.writeInt(u32, @intCast(row.offset), .big);
        }
        for (rows) |row| if (row.offset > fmt.threshold) try w.writeInt(u64, row.offset, .big);
    }
    for (order) |i| try v.writeInt(u32, i, .big);
    for ([_]*std.Io.Writer{ w, v }) |writer| {
        try writer.writeAll(p.sum.bytes());
        const sum = pack.checksum(p.sum.algo, writer.buffered());
        try writer.writeAll(sum.bytes());
    }
    return .{ .idx = w.buffered(), .rev = v.buffered() };
}
