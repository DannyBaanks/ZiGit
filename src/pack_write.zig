const std = @import("std");
const o = @import("object.zig");
const Repo = @import("repo.zig").Repo;
const pack = @import("pack.zig");
const delta = @import("delta.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const List = std.ArrayList(u8);
pub const Options = struct { window: usize = 10, depth: usize = 50, ofs: bool = false };
const Item = struct { id: o.Oid, obj: o.Object, offset: usize, depth: usize = 0 };

fn distance(a: A, out: *List, n: usize) !void {
    var b: [10]u8 = undefined;
    var i: usize = b.len - 1;
    var d = n;
    b[i] = @intCast(d & 127);
    while (d >= 128) {
        d = (d >> 7) - 1;
        i -= 1;
        b[i] = @as(u8, @truncate(d)) | 128;
    }
    try out.appendSlice(a, b[i..]);
}

const stream = @import("pack_stream.zig");
pub fn encode(repo: *const Repo, input: Str, opt: Options) !stream.Source {
    const src = try stream.Source.spool(repo.io, repo.commonDir(), repo.algo);
    errdefer src.close();
    var buf: [65536]u8 = undefined;
    var w = src.file.writer(repo.io, &buf);
    try send(repo, input, opt, &w.interface);
    try w.interface.flush();
    return src;
}
pub fn send(repo: *const Repo, input: Str, opt: Options, dest: *std.Io.Writer) !void {
    const a = repo.gpa;
    var ids: std.AutoHashMapUnmanaged(o.Oid, void) = .empty;
    var lines = std.mem.splitScalar(u8, input, '\n');
    var order: std.ArrayList(o.Oid) = .empty;
    while (lines.next()) |line| {
        if (line.len == 0 and lines.peek() == null) break;
        if (line.len < repo.algo.hexLen()) return error.InvalidOid;
        const id = try o.Oid.parseHex(repo.algo, line[0..repo.algo.hexLen()]);
        if ((try ids.getOrPut(a, id)).found_existing) continue;
        try order.append(a, id);
    }
    return sendIds(repo, order.items, opt, dest);
}
pub fn sendIds(repo: *const Repo, order: []const o.Oid, opt: Options, dest: *std.Io.Writer) !void {
    return sendObjects(repo, order, null, opt, dest);
}
/// Fast-import owns the staged object data until pack publication.
pub fn sendObjects(repo: *const Repo, order: []const o.Oid, objects: ?[]const o.Object, opt: Options, dest: *std.Io.Writer) !void {
    const a = repo.gpa;
    var items: std.ArrayList(Item) = .empty;
    var buf: [65536]u8 = undefined;
    var hashed = dest.hashed(stream.CountHash{ .hash = .init(repo.algo) }, &buf);
    const w = &hashed.writer;
    try w.writeAll("PACK\x00\x00\x00\x02");
    try w.writeInt(u32, std.math.cast(u32, order.len) orelse return error.TooLarge, .big);
    var reader = repo.*;
    reader.gpa = std.heap.smp_allocator;
    defer for (items.items) |it| it.obj.deinit(reader.gpa);
    var retained: usize = 0;
    const capacity = 16 << 20;
    for (order, 0..) |id, i| {
        const obj = if (objects) |staged| o.Object{ .kind = staged[i].kind, .data = try reader.gpa.dupe(u8, staged[i].data) } else try @import("pack_store.zig").readOrStream(&reader, id, w) orelse continue;
        var kept = false;
        defer if (!kept) obj.deinit(reader.gpa);
        const eligible = opt.window != 0 and obj.data.len <= capacity and (obj.kind != .blob or obj.data.len <= repo.pack_cache.big_file);
        var item = Item{ .id = id, .obj = obj, .offset = hashed.hasher.count + w.end };
        var kind: u8 = switch (obj.kind) {
            .commit => 1,
            .tree => 2,
            .blob => 3,
            .tag => 4,
        };
        var payload: Str = obj.data;
        var base: ?Item = null;
        var j = items.items.len;
        var local = std.heap.stackFallback(64 << 10, std.heap.page_allocator);
        const scratch = local.get();
        var best: ?[]u8 = null;
        defer if (best) |code| scratch.free(code);
        while (eligible and j > 0) {
            j -= 1;
            const candidate = items.items[j];
            if (candidate.obj.kind != obj.kind or candidate.depth >= @min(opt.depth, pack.max_depth)) continue;
            const code = try delta.encode(scratch, candidate.obj.data, obj.data);
            if (code.len + repo.algo.len() < payload.len) {
                if (best) |old| scratch.free(old);
                best = code;
                payload = code;
                base = candidate;
            } else scratch.free(code);
        }
        if (base != null) kind = if (opt.ofs) 6 else 7;
        var b: u8 = (kind << 4) | @as(u8, @intCast(payload.len & 15));
        if (payload.len >= 16) b |= 128;
        var out: List = .empty;
        const a_header = scratch;
        defer out.deinit(a_header);
        try out.append(a_header, b);
        if (payload.len >= 16) try delta.putSize(a_header, &out, payload.len >> 4);
        if (base) |parent| {
            item.depth = parent.depth + 1;
            if (opt.ofs) try distance(a_header, &out, item.offset - parent.offset) else try out.appendSlice(a_header, parent.id.bytes());
        }
        try w.writeAll(out.items);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var compressor = try std.compress.flate.Compress.init(w, &window, .zlib, .default);
        try compressor.writer.writeAll(payload);
        try compressor.finish();
        if (eligible) {
            while (items.items.len >= opt.window or retained + obj.data.len > capacity) {
                const old = items.orderedRemove(0);
                retained -= old.obj.data.len;
                old.obj.deinit(reader.gpa);
            }
            try items.append(a, item);
            retained += obj.data.len;
            kept = true;
        }
    }
    try w.flush();
    const sum = hashed.hasher.hash.finish();
    try dest.writeAll(sum.bytes());
}

const Dir = std.Io.Dir;
pub const Output = struct { dir: Dir, path: Str, data: Str = "", source: ?stream.Source = null, exclusive: bool = false };
/// Stage every file before publishing. Keep a hard link to any old file
/// until the index (last) is visible, so earlier renames can be undone.
pub fn publish(a: A, io: std.Io, files: []const Output) !void {
    var tmp: [5]Str = undefined;
    var old: [5]?Str = @splat(null);
    var staged: usize = 0;
    var done: usize = 0;
    defer for (files[0..staged], 0..) |f, i| {
        if (i >= done) f.dir.deleteFile(io, tmp[i]) catch {};
        if (old[i]) |backup| f.dir.deleteFile(io, backup) catch {};
    };
    errdefer for (files[0..done], 0..) |f, i| {
        if (old[i]) |backup| f.dir.rename(backup, f.dir, f.path, io) catch {} else f.dir.deleteFile(io, f.path) catch {};
    };
    for (files, 0..) |f, i| {
        const parent = std.fs.path.dirname(f.path) orelse ".";
        var nonce: u64 = undefined;
        io.random(std.mem.asBytes(&nonce));
        const name = try std.fmt.allocPrint(a, "tmp_pack_{x}", .{nonce});
        tmp[i] = try std.fs.path.join(a, &.{ parent, name });
        const file = try f.dir.createFile(io, tmp[i], .{ .exclusive = true, .permissions = Repo.object_permissions });
        staged += 1;
        defer file.close(io);
        var buffer: [65536]u8 = undefined;
        var w = file.writer(io, &buffer);
        if (f.source) |src| try src.copy(&w.interface) else try w.interface.writeAll(f.data);
        try w.interface.flush();
        if (f.exclusive) continue;
        const backup = try std.fmt.allocPrint(a, "{s}.old", .{tmp[i]});
        f.dir.hardLink(f.path, f.dir, backup, io, .{}) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return e,
        };
        old[i] = backup;
    }
    for (files, 0..) |f, i| {
        if (f.exclusive) try f.dir.renamePreserve(tmp[i], f.dir, f.path, io) else try f.dir.rename(tmp[i], f.dir, f.path, io);
        done += 1;
    }
}
