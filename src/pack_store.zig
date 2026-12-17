const std = @import("std");
const pack = @import("pack.zig");
const index = @import("pack_index.zig");
const Repo = @import("repo.zig").Repo;
const o = @import("object.zig");
const Str = []const u8;

/// A command may walk many objects from the same pack. Retain only the
/// last verified pack, evicting it before decoding another.
pub const Cache = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    current: ?pack.Pack = null,

    fn get(cache: *Cache, repo: *const Repo, id: o.Oid) !?o.Object {
        const p = cache.current orelse return null;
        const obj = p.entries[p.by_id.get(id) orelse return null].obj;
        return .{ .kind = obj.kind, .data = try repo.gpa.dupe(u8, obj.data) };
    }
};

pub fn lookup(repo: *const Repo, id: ?o.Oid, prefix: Str, found: *?o.Oid) !?o.Object {
    const cache = repo.pack_cache;
    if (id) |wanted| if (try cache.get(repo, wanted)) |obj| return obj;
    var dir = repo.commonDir().openDir(repo.io, "objects/pack", .{ .iterate = true }) catch return null;
    defer dir.close(repo.io);
    var it = dir.iterate();
    while (try it.next(repo.io)) |file| {
        if (!std.mem.endsWith(u8, file.name, ".idx")) continue;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const bytes = dir.readFileAlloc(repo.io, file.name, a, .limited(pack.limit)) catch continue;
        const idx = index.parse(a, repo.algo, bytes) catch continue;
        var buf: [64]u8 = undefined;
        for (idx.rows) |row| {
            if (id) |wanted| {
                if (!row.id.eql(wanted)) continue;
                const name = try std.fmt.allocPrint(a, "{s}.pack", .{file.name[0 .. file.name.len - 4]});
                cache.current = null;
                _ = cache.arena.reset(.free_all);
                const data = dir.readFileAlloc(repo.io, name, cache.arena.allocator(), .limited(pack.limit)) catch break;
                const p = pack.decode(cache.arena.allocator(), repo.algo, data) catch break;
                idx.verify(p) catch break;
                cache.current = p;
                return cache.get(repo, wanted);
            }
            if (std.mem.startsWith(u8, row.id.hex(&buf), prefix)) {
                if (found.*) |old| if (!old.eql(row.id)) return error.Ambiguous;
                found.* = row.id;
            }
        }
    }
    return null;
}

pub fn read(repo: *const Repo, oid: *const o.Oid) Repo.ReadError!o.Object {
    var ignored: ?o.Oid = null;
    return (lookup(repo, oid.*, "", &ignored) catch return error.ReadFailed) orelse error.MissingObject;
}
