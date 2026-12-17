//! Shared graph traversal, pack validation and ref publication.
const Source = @import("pack_stream.zig").Source;
const std = @import("std");
const o = @import("object.zig");
const tree = @import("tree.zig");
const commit = @import("commit.zig");
const pack = @import("pack.zig");
const pw = @import("pack_write.zig");
const refs = @import("refs.zig");
const Repo = @import("repo.zig").Repo;
const Ctx = @import("main.zig").Ctx;
const Oid = o.Oid;
const Str = []const u8;
pub fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
pub fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}
pub fn fmt(c: *Ctx, comptime f: Str, args: anytype) Str {
    return std.fmt.allocPrint(c.gpa, f, args) catch c.die("out of memory", .{});
}
pub fn hex(c: *Ctx, id: Oid) Str {
    return fmt(c, "{x}", .{id.bytes()});
}
pub fn open(c: *Ctx, path: Str) !Repo {
    var env = try c.env.clone(c.gpa);
    try env.put("GIT_DIR", path);
    var fail: @import("repo.zig").OpenFailure = .{};
    return @import("repo.zig").open(c.io, c.gpa, &env, &fail);
}
const Set = @import("wire_depth.zig").Set;
pub const Graph = struct {
    cuts: ?*const Set = null,
    repo: *const Repo,
    incoming: ?*const pack.Pack = null,
    seen: std.AutoHashMapUnmanaged(Oid, o.Kind) = .empty,
    const Edge = struct { id: Oid, kind: ?o.Kind = null };
    fn get(g: *Graph, id: Oid) !o.Object {
        if (g.incoming) |p| if (p.by_id.get(id)) |i| {
            if (p.entries[i].kind == .blob) return .{ .kind = .blob, .data = &.{} };
            return p.read(&g.repo.pack_cache.bases, i);
        };
        var r = g.repo.*;
        r.gpa = std.heap.smp_allocator;
        return try @import("pack_store.zig").readOrStream(&r, id, null) orelse .{ .kind = .blob, .data = &.{} };
    }
    // Parent-only walks also serve as the fast-forward test.
    pub fn walk(g: *Graph, roots: []const Oid, parents: bool, output: ?*std.ArrayList(Oid)) !void {
        const a = g.repo.gpa;
        var pending: std.ArrayList(Edge) = .empty;
        defer pending.deinit(a);
        for (roots) |id| try pending.append(a, .{ .id = id });
        while (pending.pop()) |edge| {
            const id = edge.id;
            const item = try g.seen.getOrPut(a, id);
            if (item.found_existing) {
                if (edge.kind != null and edge.kind.? != item.value_ptr.*) return error.BadLink;
                continue;
            }
            const obj = try g.get(id);
            defer obj.deinit(std.heap.smp_allocator);
            if (edge.kind != null and edge.kind.? != obj.kind) return error.BadLink;
            item.value_ptr.* = obj.kind;
            if (output) |ids| try ids.append(a, id);
            var lines = std.mem.splitScalar(u8, obj.data, '\n');
            switch (obj.kind) {
                .blob => {},
                .tree => {
                    try tree.validate(id.algo, obj.data);
                    var it = tree.iterate(id.algo, obj.data);
                    while (try it.next()) |e| {
                        if (e.mode == 0o160000) continue;
                        try pending.append(a, .{ .id = e.oid, .kind = if (e.isTree()) .tree else .blob });
                    }
                },
                .commit => {
                    try commit.validateCommit(id.algo, obj.data);
                    const line = lines.next().?;
                    if (!parents) try pending.append(a, .{ .id = try Oid.parseHex(id.algo, line[5..]), .kind = .tree });
                    if (g.cuts) |cuts| if (cuts.contains(id)) continue;
                    while (lines.next()) |l| {
                        if (!starts(l, "parent ")) break;
                        try pending.append(a, .{ .id = try Oid.parseHex(id.algo, l[7..]), .kind = .commit });
                    }
                },
                .tag => {
                    try commit.validateTag(id.algo, obj.data);
                    const target = try Oid.parseHex(id.algo, lines.next().?[7..]);
                    try pending.append(a, .{ .id = target, .kind = o.Kind.parse(lines.next().?[5..]) });
                },
            }
        }
    }
    pub fn ancestor(g: Graph, old: Oid, new: Oid) !bool {
        var history: Graph = .{ .repo = g.repo, .incoming = g.incoming };
        try history.walk(&.{new}, true, null);
        return history.seen.contains(old);
    }
};
pub fn encode(repo: *const Repo, wants: []const Oid, haves: []const Oid, ofs: bool, w: *std.Io.Writer) !void {
    return encodeDepth(repo, wants, haves, ofs, w, null);
}
pub fn encodeDepth(repo: *const Repo, wants: []const Oid, haves: []const Oid, ofs: bool, w: *std.Io.Writer, cuts: ?*const Set) !void {
    var local = repo.*;
    local.gpa = std.heap.smp_allocator;
    var g: Graph = .{ .repo = &local, .cuts = cuts };
    defer g.seen.deinit(local.gpa);
    try g.walk(haves, false, null);
    var ids: std.ArrayList(Oid) = .empty;
    defer ids.deinit(local.gpa);
    try g.walk(wants, false, &ids);
    g.seen.clearAndFree(local.gpa);
    return pw.sendIds(repo, ids.items, .{ .ofs = ofs }, w);
}
pub fn install(c: *Ctx, r: *const Repo, data: ?Source, updates: []const refs.Update, extra: []const Oid, deny_ff: bool, msg: Str, fetch_head: ?Str) !void {
    const a = c.gpa;
    const p = if (data) |src| try src.scan(a, r.pack_cache.bases.limit) else null;
    return installDecoded(c, r, p, updates, extra, deny_ff, msg, fetch_head);
}
pub fn installDecoded(c: *Ctx, r: *const Repo, p: ?pack.Pack, updates: []const refs.Update, extra: []const Oid, deny_ff: bool, msg: Str, fetch_head: ?Str) !void {
    return installDepth(c, r, p, updates, extra, deny_ff, msg, fetch_head, null);
}
pub fn installDepth(c: *Ctx, r: *const Repo, p: ?pack.Pack, updates: []const refs.Update, extra: []const Oid, deny_ff: bool, msg: Str, fetch_head: ?Str, cuts: ?*const Set) !void {
    const a = c.gpa;
    var graph: Graph = .{ .repo = r, .cuts = cuts, .incoming = if (p) |*value| value else null };
    try graph.walk(extra, false, null);
    const zero: Oid = .{ .algo = r.algo };
    for (updates) |u| {
        const id = u.new orelse continue;
        if (id.eql(zero)) continue;
        try graph.walk(&.{id}, false, null);
        if (starts(u.name, "refs/heads/")) {
            if (graph.seen.get(id) != .commit) return error.NotCommit;
            if (deny_ff) if (u.old) |old| if (!old.eql(zero) and !try graph.ancestor(old, id)) return error.NonFastForward;
        }
    }
    var tx = try @import("cmd_refs.zig").transaction(c, r, msg, false);
    defer tx.deinit();
    const dir = r.commonDir();
    var created: []const pw.Output = &.{};
    errdefer for (created) |f| dir.deleteFile(c.io, f.path) catch {};
    if (p) |incoming| {
        if (incoming.entries.len > 0) {
            const stem = fmt(c, "objects/pack/pack-{x}", .{incoming.sum.bytes()});
            const idx = fmt(c, "{s}.idx", .{stem});
            if (dir.access(c.io, idx, .{})) |_| {} else |e| {
                if (e != error.FileNotFound) return e;
                const files = try @import("pack_index.zig").build(a, incoming, .{});
                const out = try a.alloc(pw.Output, 3);
                out[0] = .{ .dir = dir, .path = fmt(c, "{s}.pack", .{stem}), .source = incoming.source, .exclusive = true };
                out[1] = .{ .dir = dir, .path = fmt(c, "{s}.rev", .{stem}), .data = files.rev, .exclusive = true };
                out[2] = .{ .dir = dir, .path = idx, .data = files.idx, .exclusive = true };
                try pw.publish(a, c.io, out);
                created = out;
            }
        }
    }
    if (eq(msg, "push")) try @import("sign_hooks.zig").receive(c, r, updates, true);
    try tx.prepare(updates);
    if (fetch_head) |bytes| try tx.stageFetchHead(bytes);
    if (cuts) |boundary| {
        for (boundary.keys()) |id| if (graph.seen.get(id) != .commit) return error.InvalidShallow;
        try tx.stageShallow(boundary, &graph.seen);
    }
    try tx.commitAtomic();
    if (eq(msg, "push")) @import("sign_hooks.zig").receive(c, r, updates, false) catch {};
}
