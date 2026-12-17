//! Pack data stays on disk. Only offsets and object identities survive a scan.
const std = @import("std");
const o = @import("object.zig");
const pack = @import("pack.zig");
const delta = @import("delta.zig");
const Cache = @import("pack_cache.zig").Cache;
const Inflate = @import("vendor/flate/Decompress.zig");
const Io = std.Io;
const A = std.mem.Allocator;
const tmp = std.heap.smp_allocator;
const Header = struct {
    start: u64,
    size: usize,
    kind: ?o.Kind = null,
    ofs: ?u64 = null,
    ref: ?o.Oid = null,
};

fn header(r: *Io.Reader, algo: o.Algo, offset: u64) !Header {
    if (offset < 12) return error.BadOffset;
    const b = try r.takeByte();
    const n = if (b < 128) b & 15 else try delta.size(r, b & 15, 4);
    if (n == std.math.maxInt(usize)) return error.TooLarge;
    var h: Header = .{ .start = offset, .size = n };
    switch ((b >> 4) & 7) {
        1 => h.kind = .commit,
        2 => h.kind = .tree,
        3 => h.kind = .blob,
        4 => h.kind = .tag,
        6 => h.ofs = try pack.distance(r, @intCast(offset)),
        7 => h.ref = o.Oid.fromBytes(algo, try r.take(algo.len())),
        else => return error.BadType,
    }
    return h;
}

fn inflate(r: *Io.Reader, n: usize) ![]u8 {
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var d = Inflate.init(r, .zlib, &window);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(tmp);
    try d.reader.appendRemaining(tmp, &bytes, .limited(n + 1));
    if (bytes.items.len != n or std.hash.Adler32.hash(bytes.items) != d.container_metadata.zlib.adler) return error.BadStream;
    return bytes.toOwnedSlice(tmp);
}

pub const Source = struct {
    file: Io.File,
    io: Io,
    algo: o.Algo,

    /// Walk headers first. Unwind with at most one base, program and
    /// result live at once, even with caching disabled.
    pub fn resolve(s: Source, cache: *Cache, index: anytype, offset: u64) !o.Object {
        var buf: [8192]u8 = undefined;
        var reader = s.file.reader(s.io, &buf);
        const r = &reader.interface;
        var chain: [pack.max_depth]struct { pos: u64, data: u64, size: usize } = undefined;
        var depth: usize = 0;
        var pos = offset;
        var obj = while (true) {
            if (try cache.get(pos)) |base| break base;
            try reader.seekTo(pos);
            const h = try header(r, s.algo, pos);
            if (h.kind) |kind| break o.Object{ .kind = kind, .data = try inflate(r, h.size) };
            if (depth == chain.len) return error.TooDeep;
            chain[depth] = .{ .pos = pos, .data = reader.logicalPos(), .size = h.size };
            depth += 1;
            pos = h.ofs orelse try index.offsetOf(h.ref.?);
        };
        errdefer obj.deinit(tmp);
        while (depth > 0) {
            try cache.put(pos, obj);
            depth -= 1;
            const item = chain[depth];
            pos = item.pos;
            try reader.seekTo(item.data);
            const code = try inflate(r, item.size);
            defer tmp.free(code);
            const result = try delta.apply(tmp, obj.data, code, std.math.maxInt(u32));
            obj.deinit(tmp);
            obj.data = result;
        }
        return obj;
    }
};
