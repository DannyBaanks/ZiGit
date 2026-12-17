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

pub fn encode(repo: *const Repo, input: Str, opt: Options) !Str {
    const a = repo.gpa;
    var items: std.ArrayList(Item) = .empty;
    var ids: std.AutoHashMapUnmanaged(o.Oid, void) = .empty;
    var lines = std.mem.splitScalar(u8, input, '\n');
    var out: List = .empty;
    try out.appendSlice(a, "PACK\x00\x00\x00\x02\x00\x00\x00\x00");
    var budget: usize = pack.limit;
    while (lines.next()) |line| {
        if (line.len == 0 and lines.peek() == null) break;
        if (line.len < repo.algo.hexLen()) return error.InvalidOid;
        const id = try o.Oid.parseHex(repo.algo, line[0..repo.algo.hexLen()]);
        if ((try ids.getOrPut(a, id)).found_existing) continue;
        const obj = try repo.readObject(&id);
        if (obj.data.len > budget or items.items.len >= pack.max_entries) return error.TooLarge;
        budget -= obj.data.len;
        var item = Item{ .id = id, .obj = obj, .offset = out.items.len };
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
        while (j > items.items.len -| opt.window) {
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
        try out.append(a, b);
        if (payload.len >= 16) try delta.putSize(a, &out, payload.len >> 4);
        if (base) |parent| {
            item.depth = parent.depth + 1;
            if (opt.ofs) try distance(a, &out, item.offset - parent.offset) else try out.appendSlice(a, parent.id.bytes());
        }
        const z = try o.deflateWithHeader(scratch, "", payload);
        defer scratch.free(z);
        try out.appendSlice(a, z);
        try items.append(a, item);
    }
    std.mem.writeInt(u32, out.items[8..12], @intCast(items.items.len), .big);
    const sum = pack.checksum(repo.algo, out.items);
    try out.appendSlice(a, sum.bytes());
    return out.items;
}

const Dir = std.Io.Dir;
pub const Output = struct { dir: Dir, path: Str, data: Str, exclusive: bool = false };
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
        var w = file.writer(io, &.{});
        try w.interface.writeAll(f.data);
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
