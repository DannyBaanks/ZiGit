//! Shared object inventory and iterative reachability walk. Do not sweep if
//! any root, index, reflog or reachable edge could not be read.
const std = @import("std");
const o = @import("object.zig");
const refs = @import("refs.zig");
const index = @import("index.zig");
const pack = @import("pack.zig");
const pi = @import("pack_index.zig");
const Dir = std.Io.Dir;
const Str = []const u8;
const Id = o.Oid;
pub const eq = @import("worktree.zig").eq;
pub const starts = @import("worktree.zig").starts;
pub const Node = struct {
    loose: ?Str = null,
    in_pack: bool = false,
    kept: bool = false,
    live: bool = false,
    referenced: bool = false,
    kind: ?o.Kind = null,
    expected: ?o.Kind = null,
    label: Str = "",
    parent: ?Id = null,
};
const Archive = struct { base: Str, rows: []pi.Row };
pub const Graph = struct {
    r: *@import("repo.zig").Repo,
    c: *@import("main.zig").Ctx,
    nodes: std.AutoArrayHashMapUnmanaged(Id, Node) = .empty,
    packs: std.ArrayList(Archive) = .empty,
    queue: std.ArrayList(Id) = .empty,
    logs: std.ArrayList(Str) = .empty,
    unborn: ?Str = null,
    has_refs: bool = false,
    names: bool = false,
    checking: bool = false,
    ref_errors: u8 = 0,

    pub fn fmt(g: *Graph, comptime f: Str, args: anytype) Str {
        var s: refs.Store = .{ .repo = g.r };
        return s.fmt(f, args);
    }
    pub fn node(g: *Graph, id: Id) !*Node {
        const n = try g.nodes.getOrPut(g.c.gpa, id);
        if (!n.found_existing) n.value_ptr.* = .{};
        return n.value_ptr;
    }
    pub fn read(g: *Graph, path: Str) !?Str {
        return g.r.commonDir().readFileAlloc(g.c.io, path, g.c.gpa, .unlimited) catch |e| if (e == error.FileNotFound) null else e;
    }
    pub fn inventory(g: *Graph) !void {
        const io = g.c.io;
        var d = try g.r.commonDir().openDir(io, "objects", .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |sub| {
            if (sub.kind != .directory or (sub.name.len != 2 and !eq(sub.name, "pack"))) continue;
            var dir = try d.openDir(io, sub.name, .{ .iterate = true, .follow_symlinks = false });
            defer dir.close(io);
            var files = dir.iterate();
            while (try files.next(io)) |file| {
                if (file.kind != .file) continue;
                if (sub.name.len == 2) {
                    const id = Id.parseHex(g.r.algo, g.fmt("{s}{s}", .{ sub.name, file.name })) catch continue;
                    (try g.node(id)).loose = g.fmt("objects/{s}/{s}", .{ sub.name, file.name });
                } else if (std.mem.endsWith(u8, file.name, ".idx")) {
                    const a = g.c.gpa;
                    const base = g.fmt("objects/pack/{s}", .{file.name[0 .. file.name.len - 4]});
                    const idx = try pi.parse(a, g.r.algo, try dir.readFileAlloc(io, file.name, a, .unlimited));
                    const src = try @import("pack_stream.zig").Source.open(io, g.r.commonDir(), g.fmt("{s}.pack", .{base}), g.r.algo);
                    defer src.close();
                    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                    defer arena.deinit();
                    const p = try src.scan(arena.allocator(), g.r.pack_cache.bases.limit);
                    try idx.verify(p);
                    const kept = try g.read(g.fmt("{s}.keep", .{base})) != null;
                    for (idx.rows) |row| {
                        const n = try g.node(row.id);
                        n.in_pack = true;
                        n.kind = p.entries[p.by_id.get(row.id).?].kind;
                        n.kept = n.kept or kept;
                    }
                    try g.packs.append(a, .{ .base = base, .rows = idx.rows });
                }
            }
        }
    }
    pub fn mark(g: *Graph, id: Id) !void {
        const n = try g.node(id);
        if (n.live) return;
        n.live = true;
        try g.queue.append(g.c.gpa, id);
    }
    fn cacheTree(g: *Graph, t: index.Cache) anyerror!void {
        if (t.oid) |id| try g.mark(id);
        for (t.children.items) |child| try g.cacheTree(child);
    }
    fn rootsAt(g: *Graph, dir: Dir, prefix: Str, logs: bool) !void {
        var r = g.r.*;
        r.dir = dir;
        r.common = .{ .dir = g.r.commonDir(), .path = g.r.path };
        var store: refs.Store = .{ .repo = &r };
        const head = try store.follow("HEAD");
        const head_label = if (prefix.len == 0 and g.r.common != null) "main-worktree/HEAD" else g.fmt("{s}HEAD", .{prefix});
        const odd = g.checking and !eq(head.name, "HEAD") and !starts(head.name, "refs/heads/");
        if (odd) {
            try g.c.err.print("error: {s} points to something strange ({s})\n", .{ head_label, head.name });
            g.ref_errors |= 8;
        }
        if (head.value.oid) |id| {
            if (g.checking and eq(head.name, "HEAD") and !g.r.hasObject(&id)) {
                if (std.mem.allEqual(u8, id.bytes(), 0)) {
                    try g.c.err.print("error: {s}: detached HEAD points at nothing\n", .{head_label});
                    g.ref_errors |= 8;
                } else {
                    try g.c.err.print("error: {s}: invalid sha1 pointer {x}\n", .{ head_label, id.bytes() });
                    g.ref_errors |= 2;
                }
            } else {
                try g.mark(id);
                (try g.node(id)).label = head.name;
            }
            g.has_refs = true;
        } else if (!odd and prefix.len == 0) g.unborn = head.name;
        for (try store.list()) |ref| {
            const id = ref.value.oid orelse return error.BadRef;
            if (g.checking and prefix.len == 0 and starts(ref.name, "refs/heads/")) {
                if (g.r.readHeader(&id)) |header| {
                    if (header.kind != .commit) {
                        try g.c.err.print("error: {s}: not a commit\n", .{ref.name});
                        g.ref_errors |= 8;
                    }
                } else |_| {}
            }
            try g.mark(id);
            const n = try g.node(id);
            if (n.label.len == 0) n.label = ref.name;
            g.has_refs = true;
        }
        if (try g.read(g.fmt("{s}index", .{prefix}))) |data| {
            const idx = try index.Index.decode(r.gpa, r.algo, data, g.c.err);
            for (idx.entries.items) |e| if (e.stat.mode != 0o160000) {
                try g.mark(e.oid);
                const n = try g.node(e.oid);
                n.label = g.fmt(":{s}", .{e.path});
                n.expected = .blob;
            };
            if (idx.cache) |t| try g.cacheTree(t);
        }
        if (!logs) return;
        var d = dir.openDir(r.io, "logs", .{ .iterate = true }) catch |e| if (e == error.FileNotFound) return else return e;
        defer d.close(r.io);
        var walker = try d.walk(r.gpa);
        defer walker.deinit();
        while (try walker.next(r.io)) |f| {
            if (f.kind == .directory) continue;
            if (f.kind != .file) return error.BadLog;
            const path = g.fmt("{s}logs/{s}", .{ prefix, f.path });
            try g.logs.append(r.gpa, path);
            var lines = std.mem.tokenizeScalar(u8, (try g.read(path)) orelse return error.BadLog, '\n');
            while (lines.next()) |line| {
                var fields = std.mem.splitScalar(u8, line, ' ');
                for (0..2) |_| {
                    const id = try Id.parseHex(r.algo, fields.next() orelse return error.BadLog);
                    if (!std.mem.allEqual(u8, id.bytes(), 0)) try g.mark(id);
                }
            }
        }
    }
    pub fn roots(g: *Graph, logs: bool) !void {
        const io = g.c.io;
        try g.rootsAt(g.r.commonDir(), "", logs);
        var d = g.r.commonDir().openDir(io, "worktrees", .{ .iterate = true }) catch |e| if (e == error.FileNotFound) return else return e;
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |f| {
            if (f.kind != .directory) return error.BadWorktree;
            var dir = try d.openDir(io, f.name, .{ .follow_symlinks = false });
            defer dir.close(io);
            try g.rootsAt(dir, g.fmt("worktrees/{s}/", .{f.name}), logs);
        }
    }
    fn edge(g: *Graph, id: Id, live: bool, parent: Id, kind: ?o.Kind, suffix: Str) !void {
        const n = try g.node(id);
        n.referenced = true;
        if (live and !n.live) {
            n.expected = kind;
            n.parent = parent;
            const label = g.nodes.get(parent).?.label;
            if (g.names and label.len > 0) n.label = g.fmt("{s}{s}", .{ label, suffix });
        }
        if (live) try g.mark(id);
    }
    pub fn edges(g: *Graph, parent: Id, obj: o.Object, live: bool) !void {
        switch (obj.kind) {
            .blob => {},
            .tree => {
                var it = @import("tree.zig").iterate(g.r.algo, obj.data);
                while (try it.next()) |e| if (e.mode != 0o160000) try g.edge(e.oid, live, parent, if (e.isTree()) .tree else .blob, if (g.names and e.isTree()) g.fmt("{s}/", .{e.name}) else e.name);
            },
            .commit, .tag => {
                var lines = std.mem.splitScalar(u8, obj.data, '\n');
                const key: Str = if (obj.kind == .commit) "tree " else "object ";
                const first = lines.next().?;
                if (!starts(first, key)) return error.BadHeader;
                try g.edge(try Id.parseHex(g.r.algo, first[key.len..]), live, parent, if (obj.kind == .commit) .tree else null, if (obj.kind == .commit) ":" else "^{}");
                if (obj.kind == .commit) while (lines.next()) |line| {
                    if (!starts(line, "parent ")) break;
                    try g.edge(try Id.parseHex(g.r.algo, line[7..]), live, parent, .commit, "^");
                };
            },
        }
    }
    pub fn walk(g: *Graph) !void {
        var i: usize = 0;
        while (i < g.queue.items.len) : (i += 1) {
            const id = g.queue.items[i];
            if (g.nodes.get(id).?.kind == .blob) continue;
            var reader = g.r.*;
            reader.gpa = std.heap.smp_allocator;
            const obj = try reader.readObject(&id);
            defer obj.deinit(reader.gpa);
            try g.edges(id, obj, true);
        }
    }
};
