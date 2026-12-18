//! Git staging index. Names and cache nodes borrow the input or live in the
//! command arena, which must outlive the Index.
const std = @import("std");
const object = @import("object.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Algo = object.Algo;
const Oid = object.Oid;
const Bytes = []const u8;

pub const assume: u32 = 0x8000;
pub const skip: u32 = 0x40000000;
pub const intent: u32 = 0x20000000;
const extended = 0x4000;
const max_name = 0xfff;

pub const Stat = struct {
    ctime: u32 = 0,
    ctime_ns: u32 = 0,
    mtime: u32 = 0,
    mtime_ns: u32 = 0,
    dev: u32 = 0,
    ino: u32 = 0,
    mode: u32,
    uid: u32 = 0,
    gid: u32 = 0,
    size: u32 = 0,
};

pub const Entry = struct {
    path: Bytes,
    stat: Stat,
    oid: Oid,
    stage: u2 = 0,
    flags: u32 = 0,

    pub fn debugFlags(e: Entry) u32 {
        const bits = e.flags | (@as(u32, e.stage) << 12);
        return if (bits & (skip | intent) != 0) bits | extended else bits;
    }

    fn before(a: Entry, b: Entry) bool {
        return switch (std.mem.order(u8, a.path, b.path)) {
            .lt => true,
            .eq => a.stage < b.stage,
            .gt => false,
        };
    }
};

pub fn validPath(path: Bytes, mode: u32) bool {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or
            std.ascii.eqlIgnoreCase(part, ".git")) return false;
    }
    // Git protects NTFS aliases even on Linux. A colon selects a data
    // stream and a backslash can introduce another path component.
    var nt = std.mem.tokenizeAny(u8, path, "/\\");
    while (nt.next()) |part| {
        const end = std.mem.indexOfScalar(u8, part, ':') orelse part.len;
        const name = std.mem.trimEnd(u8, part[0..end], " .");
        if (std.ascii.eqlIgnoreCase(name, ".git") or std.ascii.eqlIgnoreCase(name, "git~1")) return false;
        if (mode == 0o120000 and std.ascii.eqlIgnoreCase(name, ".gitmodules")) return false;
    }
    return true;
}

const Cursor = struct {
    rest: Bytes,

    fn take(c: *Cursor, n: usize) !Bytes {
        if (n > c.rest.len) return error.Corrupt;
        defer c.rest = c.rest[n..];
        return c.rest[0..n];
    }

    fn until(c: *Cursor, delimiter: u8) !Bytes {
        const n = std.mem.indexOfScalar(u8, c.rest, delimiter) orelse return error.Corrupt;
        return (try c.take(n + 1))[0..n];
    }

    fn int(c: *Cursor, comptime T: type) !T {
        return std.mem.readInt(T, (try c.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }

    // OFS_DELTA uses biased base-128 digits, most significant first.
    fn stripCount(c: *Cursor, limit: usize) !usize {
        var n: usize = 0;
        while (true) {
            const digit = try c.int(u8);
            if (n > limit >> 7) return error.Corrupt;
            n = (n << 7) | (digit & 127);
            if (n > limit) return error.Corrupt;
            if (digit < 128) return n;
            n += 1;
        }
    }
};

fn writeStrip(w: *Writer, count: usize) !void {
    var buf: [10]u8 = undefined;
    var i = buf.len - 1;
    var n = count;
    buf[i] = @intCast(n & 127);
    while (n >= 128) {
        n = (n >> 7) - 1;
        i -= 1;
        buf[i] = @intCast(128 | (n & 127));
    }
    try w.writeAll(buf[i..]);
}

pub const Cache = struct {
    name: Bytes = "",
    count: i32 = -1,
    oid: ?Oid = null,
    children: std.ArrayList(Cache) = .empty,

    pub fn child(node: *Cache, name: Bytes) ?*Cache {
        for (node.children.items) |*sub| if (std.mem.eql(u8, sub.name, name)) return sub;
        return null;
    }

    pub fn invalidate(node: *Cache, path: Bytes) void {
        node.oid = null;
        node.count = -1;
        if (std.mem.indexOfScalar(u8, path, '/')) |slash| {
            if (node.child(path[0..slash])) |sub| sub.invalidate(path[slash + 1 ..]);
        } else {
            for (node.children.items, 0..) |sub, i| {
                if (std.mem.eql(u8, sub.name, path)) {
                    _ = node.children.orderedRemove(i);
                    break;
                }
            }
        }
    }

    fn read(gpa: Allocator, algo: Algo, c: *Cursor, depth: usize) error{ Corrupt, OutOfMemory }!Cache {
        if (depth > 1024) return error.Corrupt;
        var node = Cache{ .name = try c.until(0) };
        node.count = std.fmt.parseInt(i32, try c.until(' '), 10) catch return error.Corrupt;
        const n = std.fmt.parseInt(u32, try c.until('\n'), 10) catch return error.Corrupt;
        if (node.count >= 0) node.oid = Oid.fromBytes(algo, try c.take(algo.len()));
        for (0..n) |_| try node.children.append(gpa, try read(gpa, algo, c, depth + 1));
        return node;
    }

    pub fn sort(node: *Cache) void {
        std.mem.sort(Cache, node.children.items, {}, struct {
            fn lt(_: void, a: Cache, b: Cache) bool {
                if (a.name.len != b.name.len) return a.name.len < b.name.len;
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lt);
    }

    fn write(node: *const Cache, w: *Writer) Writer.Error!void {
        try w.print("{s}\x00{d} {d}\n", .{ node.name, node.count, node.children.items.len });
        if (node.oid) |oid| try w.writeAll(oid.bytes());
        for (node.children.items) |*sub| try sub.write(w);
    }
};

/// REUC stores three NUL-terminated octal modes, then only the nonzero
/// stages' raw object names. An empty slot reserves space for a conflict
/// still in the index, so removing a path remains allocation-free.
pub const ResolveUndo = struct {
    path: Bytes,
    modes: [3]u32 = @splat(0),
    ids: [3]Oid = undefined,

    pub fn entry(u: ResolveUndo, i: usize) ?Entry {
        if (u.modes[i] == 0) return null;
        return .{ .path = u.path, .stat = .{ .mode = u.modes[i] }, .oid = u.ids[i], .stage = @intCast(i + 1) };
    }

    fn read(c: *Cursor, algo: Algo) !ResolveUndo {
        var u = ResolveUndo{ .path = try c.until(0) };
        if (!validPath(u.path, 0)) return error.Corrupt;
        for (&u.modes) |*mode| {
            const digits = try c.until(0);
            for (digits) |ch| if (ch < '0' or ch > '7') return error.Corrupt;
            mode.* = std.fmt.parseInt(u32, digits, 8) catch return error.Corrupt;
            if (!validPath(u.path, mode.*)) return error.Corrupt;
        }
        for (u.modes, &u.ids) |mode, *id| {
            if (mode != 0) id.* = Oid.fromBytes(algo, try c.take(algo.len()));
        }
        return u;
    }
};

pub const Index = struct {
    version: u32 = 0,
    entries: std.ArrayList(Entry) = .empty,
    cache: ?Cache = null,
    undo: std.ArrayList(ResolveUndo) = .empty,

    fn undoPos(idx: *const Index, path: Bytes) usize {
        return std.sort.lowerBound(ResolveUndo, idx.undo.items, path, struct {
            fn compare(key: Bytes, u: ResolveUndo) std.math.Order {
                return std.mem.order(u8, key, u.path);
            }
        }.compare);
    }

    pub fn resolveUndo(idx: *const Index, path: Bytes) ?ResolveUndo {
        const pos = idx.undoPos(path);
        if (pos == idx.undo.items.len) return null;
        const u = idx.undo.items[pos];
        if (!std.mem.eql(u8, u.path, path) or std.mem.allEqual(u32, &u.modes, 0)) return null;
        return u;
    }

    fn reserveUndo(idx: *Index, gpa: Allocator, path: Bytes) !*ResolveUndo {
        const i = idx.undoPos(path);
        if (i == idx.undo.items.len or !std.mem.eql(u8, idx.undo.items[i].path, path))
            try idx.undo.insert(gpa, i, .{ .path = path });
        return &idx.undo.items[i];
    }

    pub fn lower(idx: *const Index, path: Bytes) usize {
        return std.sort.lowerBound(Entry, idx.entries.items, path, struct {
            fn compare(key: Bytes, e: Entry) std.math.Order {
                return std.mem.order(u8, key, e.path);
            }
        }.compare);
    }

    pub fn find(idx: *const Index, path: Bytes) ?*Entry {
        const i = idx.lower(path);
        if (i == idx.entries.items.len or !std.mem.eql(u8, idx.entries.items[i].path, path)) return null;
        return &idx.entries.items[i];
    }

    pub fn invalidate(idx: *Index, path: Bytes) void {
        if (idx.cache) |*cache| cache.invalidate(path);
    }

    pub fn remove(idx: *Index, path: Bytes) bool {
        const i = idx.lower(path);
        var end = i;
        const list = idx.entries.items;
        while (end < list.len and std.mem.eql(u8, list[end].path, path)) end += 1;
        if (end == i) return false;
        if (list[end - 1].stage != 0) {
            const pos = idx.undoPos(path);
            if (pos < idx.undo.items.len and std.mem.eql(u8, idx.undo.items[pos].path, path)) {
                const u = &idx.undo.items[pos];
                u.modes = @splat(0);
                for (list[i..end]) |e| {
                    if (e.stage == 0) continue;
                    u.modes[e.stage - 1] = e.stat.mode;
                    u.ids[e.stage - 1] = e.oid;
                }
            }
        }
        idx.entries.replaceRangeAssumeCapacity(i, end - i, &.{});
        idx.invalidate(path);
        return true;
    }

    pub fn put(idx: *Index, gpa: Allocator, entry: Entry) !void {
        if (entry.stage == 0) {
            _ = idx.remove(entry.path);
        } else _ = try idx.reserveUndo(gpa, entry.path);
        var i = idx.lower(entry.path);
        while (i < idx.entries.items.len) : (i += 1) {
            const old = idx.entries.items[i];
            if (!std.mem.eql(u8, old.path, entry.path) or old.stage >= entry.stage) break;
        }
        if (i < idx.entries.items.len and std.mem.eql(u8, idx.entries.items[i].path, entry.path) and idx.entries.items[i].stage == entry.stage)
            idx.entries.items[i] = entry
        else
            try idx.entries.insert(gpa, i, entry);
        idx.invalidate(entry.path);
    }

    pub fn decode(gpa: Allocator, algo: Algo, data: Bytes, err: *Writer) !Index {
        if (data.len < 12 + algo.len()) return error.ShortIndex;
        const body = data[0 .. data.len - algo.len()];
        var c = Cursor{ .rest = body };
        if (!std.mem.eql(u8, try c.take(4), "DIRC")) {
            try err.print("error: bad signature 0x{x:0>8}\n", .{std.mem.readInt(u32, data[0..4], .little)});
            return error.Corrupt;
        }
        var idx = Index{ .version = try c.int(u32) };
        if (idx.version < 2 or idx.version > 4) {
            try err.print("error: bad index version {d}\n", .{idx.version});
            return error.Corrupt;
        }
        const checksum = data[body.len..];
        if (!std.mem.allEqual(u8, checksum, 0) and !std.mem.eql(u8, checksum, object.hashWithHeader(algo, "", body).bytes())) {
            try err.writeAll("error: bad index file sha1 signature\n");
            return error.Corrupt;
        }
        const count = try c.int(u32);
        var previous: Bytes = "";
        for (0..count) |i| {
            const start = c.rest.len;
            var stat: Stat = undefined;
            inline for (std.meta.fields(Stat)) |field| @field(stat, field.name) = try c.int(u32);
            const oid = Oid.fromBytes(algo, try c.take(algo.len()));
            const flags = try c.int(u16);
            var e = Entry{ .stat = stat, .oid = oid, .stage = @truncate(flags >> 12), .flags = flags & assume, .path = undefined };
            if (flags & extended != 0) {
                const extra = @as(u32, try c.int(u16)) << 16;
                if (idx.version == 2 or extra & ~(skip | intent) != 0) return error.Corrupt;
                e.flags |= extra;
            }
            if (idx.version == 4) {
                const strip = try c.stripCount(previous.len);
                const suffix = try c.until(0);
                e.path = try std.mem.concat(gpa, u8, &.{ previous[0 .. previous.len - strip], suffix });
            } else {
                e.path = try c.until(0);
                _ = try c.take((8 - (start - c.rest.len) % 8) % 8);
            }
            if (@min(e.path.len, max_name) != flags & max_name or !validPath(e.path, e.stat.mode)) return error.Corrupt;
            if (i != 0 and !idx.entries.items[i - 1].before(e)) return error.Corrupt;
            if (e.stage != 0) _ = try idx.reserveUndo(gpa, e.path);
            try idx.entries.append(gpa, e);
            previous = e.path;
        }
        while (c.rest.len > 0) {
            const sig = try c.take(4);
            var payload = Cursor{ .rest = try c.take(try c.int(u32)) };
            if (std.mem.eql(u8, sig, "TREE")) {
                idx.cache = try Cache.read(gpa, algo, &payload, 0);
                if (payload.rest.len != 0) return error.Corrupt;
            } else if (std.mem.eql(u8, sig, "REUC")) {
                while (payload.rest.len > 0) {
                    const u = try ResolveUndo.read(&payload, algo);
                    (try idx.reserveUndo(gpa, u.path)).* = u;
                }
            } else if (!std.ascii.isUpper(sig[0])) {
                try err.print("error: index uses {s} extension, which we do not understand\n", .{sig});
                return error.Corrupt;
            } else if (!std.mem.eql(u8, sig, "UNTR") and !std.mem.eql(u8, sig, "FSMN") and !std.mem.eql(u8, sig, "EOIE") and !std.mem.eql(u8, sig, "IEOT")) {
                try err.print("ignoring {s} extension\n", .{sig});
            }
        }
        return idx;
    }

    pub fn encode(idx: *const Index, gpa: Allocator, algo: Algo) !Bytes {
        var out = Writer.Allocating.init(gpa);
        const w = &out.writer;
        var version: u32 = if (idx.version == 4) 4 else 2;
        if (version == 2) for (idx.entries.items) |e| {
            if (e.flags & (skip | intent) != 0) {
                version = 3;
                break;
            }
        };
        try w.writeAll("DIRC");
        try w.writeInt(u32, version, .big);
        try w.writeInt(u32, @intCast(idx.entries.items.len), .big);
        var previous: Bytes = "";
        for (idx.entries.items) |e| {
            const start = w.end;
            inline for (std.meta.fields(Stat)) |field| try w.writeInt(u32, @field(e.stat, field.name), .big);
            try w.writeAll(e.oid.bytes());
            const flags = e.debugFlags() | @as(u32, @intCast(@min(e.path.len, max_name)));
            try w.writeInt(u16, @truncate(flags), .big);
            if (flags & extended != 0) try w.writeInt(u16, @truncate(flags >> 16), .big);
            if (version == 4) {
                const prefix = std.mem.indexOfDiff(u8, previous, e.path) orelse previous.len;
                try writeStrip(w, previous.len - prefix);
                try w.writeAll(e.path[prefix..]);
                try w.writeByte(0);
            } else {
                try w.writeAll(e.path);
                try w.splatByteAll(0, 8 - (w.end - start) % 8);
            }
            previous = e.path;
        }
        if (idx.cache) |*cache| {
            try w.writeAll("TREE");
            const offset = w.end;
            try w.writeInt(u32, 0, .big);
            try cache.write(w);
            std.mem.writeInt(u32, out.written()[offset..][0..4], @intCast(w.end - offset - 4), .big);
        }
        var offset_undo: ?usize = null;
        for (idx.undo.items) |u| {
            if (std.mem.allEqual(u32, &u.modes, 0)) continue;
            if (offset_undo == null) {
                try w.writeAll("REUC");
                offset_undo = w.end;
                try w.writeInt(u32, 0, .big);
            }
            try w.print("{s}\x00", .{u.path});
            for (u.modes) |mode| try w.print("{o}\x00", .{mode});
            for (u.modes, 0..) |mode, i| {
                if (mode != 0) try w.writeAll(u.ids[i].bytes());
            }
        }
        if (offset_undo) |offset| std.mem.writeInt(u32, out.written()[offset..][0..4], @intCast(w.end - offset - 4), .big);
        const digest = object.hashWithHeader(algo, "", out.written());
        try w.writeAll(digest.bytes());
        return out.written();
    }
};

/// Acquire before reading the snapshot. A failed transaction removes only
/// the lock it created, never a lock acquired by another writer.
pub const Lock = struct {
    file: std.Io.File,
    path: Bytes,
    dest: Bytes,
    committed: bool = false,

    pub fn acquire(io: std.Io, path: Bytes, dest: Bytes) !Lock {
        return .{ .file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }), .path = path, .dest = dest };
    }

    pub fn commit(lock: *Lock, io: std.Io, data: Bytes) !void {
        try lock.file.writeStreamingAll(io, data);
        try std.Io.Dir.cwd().rename(lock.path, .cwd(), lock.dest, io);
        lock.committed = true;
    }

    pub fn deinit(lock: *Lock, io: std.Io) void {
        lock.file.close(io);
        if (!lock.committed) std.Io.Dir.cwd().deleteFile(io, lock.path) catch {};
    }
};

test "index round trips long names, same-path stages, flags and cache trees" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Algo{ .sha1, .sha256 }) |algo| {
        const oid = object.hash(algo, .blob, "x");
        for ([_]u32{ 2, 3, 4 }) |version| {
            var idx = Index{ .version = version, .cache = Cache{} };
            for ([_]Bytes{ "z", "a" ** 4096, "z" }) |name| {
                const stage: u2 = if (idx.find(name) != null) 2 else 1;
                try idx.put(a, .{ .path = name, .oid = oid, .stage = stage, .stat = .{ .mode = 0o100644 }, .flags = if (version == 2) assume else skip });
            }
            const raw = try idx.encode(a, algo);
            var err = Writer.Allocating.init(a);
            var copy = try Index.decode(a, algo, raw, &err.writer);
            try std.testing.expectEqual(version, copy.version);
            try std.testing.expectEqualSlices(u8, raw, try copy.encode(a, algo));
            try std.testing.expect(copy.remove("z"));
            try std.testing.expectEqual(1, copy.entries.items.len);
            try std.testing.expectError(error.Corrupt, Index.decode(a, algo, raw[0 .. raw.len - 1], &err.writer));
        }
    }
}
