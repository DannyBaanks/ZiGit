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
    var h: Header = .{ .size = n };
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

/// The inventory needs names, never the full undeltified payload.
fn scanPayload(r: *Io.Reader, algo: o.Algo, h: Header) !o.Oid {
    var hash = Hash.init(algo);
    var hdr: [o.max_header_len]u8 = undefined;
    if (h.kind) |kind| hash.update(o.header(&hdr, kind, h.size));
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var d = Inflate.init(r, .zlib, &window);
    var adler: std.hash.Adler32 = .{};
    var left = h.size;
    var buf: [32768]u8 = undefined;
    while (true) {
        const n = try d.reader.readSliceShort(&buf);
        if (n > left) return error.BadStream;
        left -= n;
        adler.update(buf[0..n]);
        if (h.kind != null) hash.update(buf[0..n]);
        if (n < buf.len) break;
    }
    if (left != 0 or adler.adler != d.container_metadata.zlib.adler) return error.BadStream;
    return hash.finish();
}

pub const Source = struct {
    bytes: ?[]const u8 = null,
    file: Io.File,
    io: Io,
    algo: o.Algo,

    /// Walk headers first. Unwind with at most one base, program and
    /// result live at once, even with caching disabled.
    pub fn resolve(s: Source, cache: *Cache, index: anytype, offset: u64) !o.Object {
        var buf: [8192]u8 = undefined;
        var reader = s.readerAt(&buf);
        const r = reader.input();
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
    pub fn open(io: Io, dir: Io.Dir, path: []const u8, algo: o.Algo) !Source {
        return .{ .io = io, .file = try dir.openFile(io, path, .{}), .algo = algo };
    }
    pub fn spool(io: Io, dir: Io.Dir, algo: o.Algo) !Source {
        var nonce: u128 = undefined;
        io.random(std.mem.asBytes(&nonce));
        var buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "tmp_pack_{x}", .{nonce});
        const file = try dir.createFile(io, name, .{ .read = true, .exclusive = true, .permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file });
        errdefer file.close(io);
        try dir.deleteFile(io, name);
        return .{ .file = file, .io = io, .algo = algo };
    }
    pub fn close(s: Source) void {
        s.file.close(s.io);
    }
    pub fn copy(s: Source, w: *Io.Writer) !void {
        var buf: [65536]u8 = undefined;
        var offset: u64 = 0;
        while (true) {
            const n = try s.file.readPositionalAll(s.io, &buf, offset);
            try w.writeAll(buf[0..n]);
            if (n < buf.len) return;
            offset += n;
        }
    }
    pub fn receive(s: Source, r: *Io.Reader) !void {
        var buf: [65536]u8 = undefined;
        var offset: u64 = 0;
        while (true) {
            const n = try r.readSliceShort(&buf);
            if (n != 0) try s.file.writePositionalAll(s.io, buf[0..n], offset);
            if (n < buf.len) return;
            offset += n;
        }
    }
    pub fn length(s: Source) !usize {
        if (s.bytes) |bytes| return bytes.len;
        return @intCast(try s.file.length(s.io));
    }
    fn readerAt(s: Source, buf: []u8) Cursor {
        if (s.bytes) |bytes| return .{ .fixed = .fixed(bytes) };
        return .{ .disk = s.file.reader(s.io, buf) };
    }
    pub fn digest(s: Source, entries: []pack.Entry) !o.Oid {
        var buf: [65536]u8 = undefined;
        var reader = s.readerAt(&buf);
        const r = reader.input();
        var hash = Hash.init(s.algo);
        hash.update(try r.take(12));
        for (entries) |*e| {
            var crc = std.hash.Crc32.init();
            var left = e.length;
            while (left > 0) {
                const bytes = try r.take(@min(left, buf.len));
                crc.update(bytes);
                hash.update(bytes);
                left -= bytes.len;
            }
            e.crc = crc.final();
        }
        return hash.finish();
    }
    pub fn scan(s: Source, a: A, limit: usize) !pack.Pack {
        var buf: [65536]u8 = undefined;
        var reader = s.readerAt(&buf);
        const r = reader.input();
        if (!std.mem.eql(u8, try r.take(4), "PACK")) return error.BadMagic;
        switch (try r.takeInt(u32, .big)) {
            2, 3 => {},
            else => return error.BadVersion,
        }
        const count = try r.takeInt(u32, .big);
        const len = try s.length();
        if (count > (len -| (12 + s.algo.len())) / 9) return error.BadCount;
        var p: pack.Pack = .{ .sum = .{ .algo = s.algo }, .entries = try a.alloc(pack.Entry, count), .source = s };
        try p.by_id.ensureTotalCapacity(a, count);
        var cache: Cache = .{ .limit = limit };
        defer cache.clear();
        for (p.entries, 0..) |*e, i| {
            const at: usize = @intCast(reader.logicalPos());
            const h = try header(r, s.algo, at);
            e.* = .{ .offset = at, .size = h.size, .base_id = h.ref };
            if (h.ofs) |pos| e.base_pos = std.sort.binarySearch(pack.Entry, p.entries[0..i], pos, order) orelse return error.BadOffset;
            const id = try scanPayload(r, s.algo, h);
            e.length = @intCast(reader.logicalPos() - at);
            if (h.kind) |kind| try p.record(a, i, kind, id);
        }
        if (reader.logicalPos() + s.algo.len() != len) return error.TrailingData;
        p.sum = o.Oid.fromBytes(s.algo, try r.take(s.algo.len()));
        if (!p.sum.eql(try s.digest(p.entries))) return error.Checksum;

        // Forward REF references can require more than one generation.
        while (p.by_id.count() < count) {
            const before = p.by_id.count();
            for (p.entries, 0..) |*e, i| {
                if (e.resolved) continue;
                const base = p.entries[e.base_pos orelse p.by_id.get(e.base_id.?) orelse continue];
                if (!base.resolved) continue;
                e.depth = base.depth + 1;
                if (e.depth > pack.max_depth) return error.TooDeep;
                e.base_id = base.id;
                const obj = try s.resolve(&cache, &p, e.offset);
                defer obj.deinit(tmp);
                try p.record(a, i, obj.kind, o.hash(s.algo, obj.kind, obj.data));
                try cache.put(e.offset, obj);
            }
            if (before == p.by_id.count()) return error.MissingBase;
        }
        return p;
    }
};

fn order(pos: u64, e: pack.Entry) std.math.Order {
    return std.math.order(pos, e.offset);
}

const Cursor = union(enum) {
    disk: Io.File.Reader,
    fixed: Io.Reader,
    fn input(c: *Cursor) *Io.Reader {
        return switch (c.*) {
            .disk => |*d| &d.interface,
            .fixed => |*r| r,
        };
    }
    fn logicalPos(c: *Cursor) u64 {
        return switch (c.*) {
            .disk => |*d| d.logicalPos(),
            .fixed => |*r| r.seek,
        };
    }
    fn seekTo(c: *Cursor, pos: u64) !void {
        switch (c.*) {
            .disk => |*d| try d.seekTo(pos),
            .fixed => |*r| {
                if (pos > r.end) return error.BadOffset;
                r.seek = @intCast(pos);
            },
        }
    }
};

pub const Hash = union(o.Algo) {
    sha1: std.crypto.hash.Sha1,
    sha256: std.crypto.hash.sha2.Sha256,
    pub fn init(algo: o.Algo) Hash {
        return switch (algo) {
            .sha1 => .{ .sha1 = .init(.{}) },
            .sha256 => .{ .sha256 = .init(.{}) },
        };
    }
    pub fn update(h: *Hash, bytes: []const u8) void {
        switch (h.*) {
            inline else => |*v| v.update(bytes),
        }
    }
    pub fn finish(h: *Hash) o.Oid {
        var id: o.Oid = .{ .algo = h.* };
        switch (h.*) {
            inline else => |*v| v.final(id.raw[0..@TypeOf(v.*).digest_length]),
        }
        return id;
    }
};

pub const CountHash = struct {
    hash: Hash,
    count: usize = 0,
    pub fn update(h: *CountHash, data: []const u8) void {
        h.hash.update(data);
        h.count += data.len;
    }
};

pub const Sideband = struct {
    writer: Io.Writer,
    out: *Io.Writer,
    pub fn init(out: *Io.Writer, buf: []u8) Sideband {
        return .{ .out = out, .writer = .{ .buffer = buf, .vtable = &.{ .drain = drain } } };
    }
    fn send(s: *Sideband, data: []const u8) Io.Writer.Error!void {
        var rest = data;
        while (rest.len != 0) {
            const n = @min(rest.len, @import("pktline.zig").max - 1);
            try s.out.print("{x:0>4}\x01", .{n + 5});
            try s.out.writeAll(rest[0..n]);
            rest = rest[n..];
        }
    }
    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const s: *Sideband = @fieldParentPtr("writer", w);
        try s.send(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data, 0..) |chunk, i| {
            for (0..if (i + 1 == data.len) splat else 1) |_| {
                try s.send(chunk);
                n += chunk.len;
            }
        }
        return n;
    }
};
