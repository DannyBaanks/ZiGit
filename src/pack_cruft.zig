//! Cruft packs (.mtimes format v1 "MTME") reader, writer, and unreachable mtime collector.
//! Follows Documentation/gitformat-pack.txt (Git 2.43.0).
const std = @import("std");
const o = @import("object.zig");
const pack = @import("pack.zig");
const pi = @import("pack_index.zig");
const m = @import("maint.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const Id = o.Oid;

pub const magic = "MTME";

pub fn parseMtimes(a: A, algo: o.Algo, data: Str, expected_count: usize, expected_pack_sum: Id) ![]u32 {
    const body = try pack.checked(algo, data);
    const h = algo.len();
    const expected_len = 12 + expected_count * 4 + h;
    if (body.len != expected_len) return error.BadMtimes;
    if (!std.mem.eql(u8, body[0..4], magic)) return error.BadMtimes;
    if (std.mem.readInt(u32, body[4..8], .big) != 1) return error.BadMtimes;
    const expected_algo: u32 = if (algo == .sha1) 1 else 2;
    if (std.mem.readInt(u32, body[8..12], .big) != expected_algo) return error.BadMtimes;
    const pack_sum = Id.fromBytes(algo, body[body.len - h ..]);
    if (!pack_sum.eql(expected_pack_sum)) return error.BadMtimes;
    const out = try a.alloc(u32, expected_count);
    for (out, 0..) |*slot, i| {
        slot.* = std.mem.readInt(u32, body[12 + i * 4 ..][0..4], .big);
    }
    return out;
}

pub fn buildMtimes(
    a: A,
    algo: o.Algo,
    p: pack.Pack,
    idx: pi.Index,
    mtimes: *const std.AutoHashMapUnmanaged(Id, u32),
    default_mtime: u32,
) !Str {
    var out = std.Io.Writer.Allocating.init(a);
    const w = &out.writer;
    try w.writeAll(magic);
    try w.writeInt(u32, 1, .big);
    try w.writeInt(u32, if (algo == .sha1) 1 else 2, .big);
    for (idx.rows) |row| {
        const ts = mtimes.get(row.id) orelse default_mtime;
        try w.writeInt(u32, ts, .big);
    }
    try w.writeAll(p.sum.bytes());
    const sum = pack.checksum(algo, w.buffered());
    try w.writeAll(sum.bytes());
    return w.buffered();
}

fn toU32Seconds(ns: i96) u32 {
    const secs = @divFloor(ns, std.time.ns_per_s);
    if (secs <= 0) return 0;
    if (secs >= std.math.maxInt(u32)) return std.math.maxInt(u32);
    return @intCast(secs);
}

fn recordMax(a: A, map: *std.AutoHashMapUnmanaged(Id, u32), id: Id, ts: u32) !void {
    const gop = try map.getOrPut(a, id);
    if (!gop.found_existing or ts > gop.value_ptr.*) gop.value_ptr.* = ts;
}

/// Collect per-object mtimes from loose objects, existing .mtimes files, and pack mtimes.
pub fn collectMtimes(g: *m.Graph) !std.AutoHashMapUnmanaged(Id, u32) {
    const a = g.c.gpa;
    const io = g.c.io;
    const d = g.r.commonDir();
    var map: std.AutoHashMapUnmanaged(Id, u32) = .empty;

    for (g.nodes.keys(), g.nodes.values()) |id, n| {
        if (n.loose) |path| {
            const st = try d.statFile(io, path, .{});
            try recordMax(a, &map, id, toU32Seconds(st.mtime.nanoseconds));
        }
    }

    for (g.packs.items) |old| {
        const mtimes_path = g.fmt("{s}.mtimes", .{old.base});
        if (try g.read(mtimes_path)) |raw| {
            const idx_path = g.fmt("{s}.idx", .{old.base});
            const idx = try pi.parse(a, g.r.algo, (try g.read(idx_path)) orelse return error.MissingIndex);
            const parsed = try parseMtimes(a, g.r.algo, raw, old.rows.len, idx.sum);
            for (old.rows, parsed) |row, ts| try recordMax(a, &map, row.id, ts);
            continue;
        }
        const pack_path = g.fmt("{s}.pack", .{old.base});
        const pack_ts = toU32Seconds((try d.statFile(io, pack_path, .{})).mtime.nanoseconds);
        for (old.rows) |row| {
            try recordMax(a, &map, row.id, pack_ts);
        }
    }
    return map;
}

fn enqueue(g: *m.Graph, queue: *std.ArrayList(Id), seen: *std.AutoHashMapUnmanaged(Id, void), id: Id) !void {
    const n = g.nodes.get(id) orelse return error.MissingObject;
    if (n.live or n.kept or (try seen.getOrPut(g.c.gpa, id)).found_existing) return;
    try queue.append(g.c.gpa, id);
}

/// Selection and retirement must agree on whether an omitted object may expire.
pub fn expiresObjects(cutoff: ?u64) bool {
    return (cutoff orelse 0) != 0;
}

test "neither an omitted cutoff nor never permits dropping a cruft object" {
    try std.testing.expect(!expiresObjects(null));
    try std.testing.expect(!expiresObjects(0));
    try std.testing.expect(expiresObjects(1));
    try std.testing.expect(expiresObjects(std.math.maxInt(u64)));
}

/// Select unreachable, non-kept objects to place in a cruft pack, respecting `expiration` cutoff.
/// Preserves objects reachable from unexpired unreachable tips (no dangling internal edges).
pub fn selectCruft(
    g: *m.Graph,
    mtimes: *const std.AutoHashMapUnmanaged(Id, u32),
    expiration: ?u64,
) !std.ArrayList(Id) {
    const a = g.c.gpa;
    var selected: std.ArrayList(Id) = .empty;
    if (expiration != null and expiration.? == std.math.maxInt(u64)) return selected;

    if (!expiresObjects(expiration)) {
        for (g.nodes.keys(), g.nodes.values()) |id, n| {
            if (!n.live and !n.kept) try selected.append(a, id);
        }
        return selected;
    }

    const cutoff = expiration.?;
    var kept_cruft: std.AutoHashMapUnmanaged(Id, void) = .empty;
    var queue: std.ArrayList(Id) = .empty;
    for (g.nodes.keys(), g.nodes.values()) |id, n| {
        if (n.live or n.kept) continue;
        const ts = mtimes.get(id) orelse return error.MissingMtime;
        if (ts > cutoff) try enqueue(g, &queue, &kept_cruft, id);
    }

    // Propagate reachability among unreachable objects so unexpired tips keep their trees/blobs/parents.
    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const id = queue.items[qi];
        try selected.append(a, id);
        if (g.nodes.get(id)) |n| if (n.kind == .blob) continue;
        var reader = g.r.*;
        reader.gpa = std.heap.smp_allocator;
        const obj = try reader.readObject(&id);
        defer obj.deinit(std.heap.smp_allocator);
        switch (obj.kind) {
            .blob => {},
            .tree => {
                var it = @import("tree.zig").iterate(g.r.algo, obj.data);
                while (try it.next()) |e| {
                    if (e.mode != 0o160000) try enqueue(g, &queue, &kept_cruft, e.oid);
                }
            },
            .commit, .tag => {
                var lines = std.mem.splitScalar(u8, obj.data, '\n');
                const key: Str = if (obj.kind == .commit) "tree " else "object ";
                const first = lines.next() orelse return error.BadHeader;
                if (!std.mem.startsWith(u8, first, key)) return error.BadHeader;
                try enqueue(g, &queue, &kept_cruft, try Id.parseHex(g.r.algo, first[key.len..]));
                if (obj.kind == .commit) while (lines.next()) |line| {
                    if (!std.mem.startsWith(u8, line, "parent ")) break;
                    try enqueue(g, &queue, &kept_cruft, try Id.parseHex(g.r.algo, line[7..]));
                };
            },
        }
    }
    return selected;
}

test "mtimes build and parse roundtrip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const id1 = try Id.parseHex(.sha1, "1111111111111111111111111111111111111111");
    const id2 = try Id.parseHex(.sha1, "2222222222222222222222222222222222222222");
    const sum = try Id.parseHex(.sha1, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    var rows = [_]pi.Row{
        .{ .id = id1, .offset = 12, .crc = 0 },
        .{ .id = id2, .offset = 40, .crc = 0 },
    };
    const fan: [1024]u8 = @splat(0);
    const idx: pi.Index = .{ .rows = &rows, .sum = sum, .fanout = &fan };
    const p: pack.Pack = .{ .sum = sum, .entries = &.{}, .source = undefined };

    var map: std.AutoHashMapUnmanaged(Id, u32) = .empty;
    try map.put(a, id1, 1700000100);
    try map.put(a, id2, 1700000200);

    const bytes = try buildMtimes(a, .sha1, p, idx, &map, 0);
    const parsed = try parseMtimes(a, .sha1, bytes, 2, sum);
    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    try std.testing.expectEqual(@as(u32, 1700000100), parsed[0]);
    try std.testing.expectEqual(@as(u32, 1700000200), parsed[1]);
}
