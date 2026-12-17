const std = @import("std");
const Source = @import("pack_stream.zig").Source;
const search = @import("selfhost_index.zig");
const Repo = @import("repo.zig").Repo;
const o = @import("object.zig");
const Str = []const u8;

pub const Cache = struct {
    idx: @import("perf_index.zig").Cache = .{},
    midx: @import("midx.zig").Cache = .{},
    bases: @import("pack_cache.zig").Cache = .{},
    big_file: usize = 512 << 20,
};

const BlobSink = @import("pack_stream.zig").BlobSink;
/// Null means the blob was streamed. Otherwise the caller owns the object.
pub fn readOrStream(repo: *const Repo, id: o.Oid, w: ?*std.Io.Writer) !?o.Object {
    const sink: BlobSink = .{ .limit = @min(16 << 20, repo.pack_cache.big_file), .writer = w };
    var buf: [80]u8 = undefined;
    if (Source.open(repo.io, repo.commonDir(), repo.objectPath(&id, &buf), repo.algo)) |src| {
        defer src.close();
        if (try sink.forward(src, null, id)) return null;
        return try repo.readObject(&id);
    } else |err| if (err != error.FileNotFound) return err;
    var found: ?o.Oid = null;
    const result = try lookupImpl(repo, id, "", &found, sink);
    if (result == null and found == null) return error.MissingObject;
    return result;
}

pub fn lookup(repo: *const Repo, id: ?o.Oid, prefix: Str, found: *?o.Oid) !?o.Object {
    return lookupImpl(repo, id, prefix, found, null);
}
fn lookupImpl(repo: *const Repo, id: ?o.Oid, prefix: Str, found: *?o.Oid, sink: ?BlobSink) !?o.Object {
    const cache = repo.pack_cache;
    var dir = repo.commonDir().openDir(repo.io, "objects/pack", .{ .iterate = true }) catch return null;
    defer dir.close(repo.io);
    var it = dir.iterate();
    var hint = if (id) |wanted| cache.midx.hint(repo, dir, wanted) else null;
    while (true) {
        const filename = hint orelse (try it.next(repo.io) orelse break).name;
        hint = null;
        if (!std.mem.endsWith(u8, filename, ".idx")) continue;
        const idx = cache.idx.load(dir, repo.io, filename, repo.algo) catch continue;
        var buf: [64]u8 = undefined;
        const start = if (id) |wanted| idx.lowerBound(wanted) else search.lowerBound(idx.rows, prefix);
        for (idx.rows[start..]) |row| {
            if (id) |wanted| {
                if (!row.id.eql(wanted)) break;
                var path: [std.fs.max_name_bytes]u8 = undefined;
                const name = try std.fmt.bufPrint(&path, "{s}.pack", .{filename[0 .. filename.len - 4]});
                const f = dir.openFile(repo.io, name, .{}) catch break;
                defer f.close(repo.io);
                cache.bases.sum = idx.sum;
                const src: Source = .{ .file = f, .io = repo.io, .algo = repo.algo };
                if (sink) |dest| if (try dest.forward(src, row.offset, wanted)) {
                    found.* = wanted;
                    return null;
                };
                const obj = src.resolve(&cache.bases, idx, row.offset) catch break;
                defer obj.deinit(std.heap.smp_allocator);
                if (!o.hash(repo.algo, obj.kind, obj.data).eql(wanted)) break;
                // Reuse small verified leaves for header + content requests.
                if (obj.data.len <= 65536) cache.bases.put(row.offset, obj) catch {};
                return .{ .kind = obj.kind, .data = try repo.gpa.dupe(u8, obj.data) };
            }
            if (std.mem.startsWith(u8, row.id.hex(&buf), prefix)) {
                if (found.*) |old| if (!old.eql(row.id)) return error.Ambiguous;
                found.* = row.id;
            } else break;
        }
    }
    return null;
}

pub fn read(repo: *const Repo, oid: *const o.Oid) Repo.ReadError!o.Object {
    var ignored: ?o.Oid = null;
    return (lookup(repo, oid.*, "", &ignored) catch return error.ReadFailed) orelse error.MissingObject;
}

/// Git grows the default abbreviation with the approximate packed count.
/// Only read the last fanout bucket, including in a multi-pack store.
pub fn autoWidth(repo: *const Repo) usize {
    var dir = repo.commonDir().openDir(repo.io, "objects/pack", .{ .iterate = true }) catch return 7;
    defer dir.close(repo.io);
    var it = dir.iterate();
    var count: usize = 0;
    while (it.next(repo.io) catch null) |file| {
        if (!std.mem.endsWith(u8, file.name, ".idx")) continue;
        const idx = dir.openFile(repo.io, file.name, .{}) catch continue;
        defer idx.close(repo.io);
        var buf: [1032]u8 = undefined;
        if ((idx.readPositionalAll(repo.io, &buf, 0) catch continue) != buf.len) continue;
        const pos: usize = if (std.mem.startsWith(u8, &buf, "\xfftOc")) 1028 else 1020;
        count +|= std.mem.readInt(u32, buf[pos..][0..4], .big);
    }
    return @max(7, (@as(usize, @bitSizeOf(usize)) - @clz(count) + 1) / 2);
}
