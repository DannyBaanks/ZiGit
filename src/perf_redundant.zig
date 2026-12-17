//! Prefer packs with unique objects, then maximize remaining coverage.
const std = @import("std");
const Graph = @import("maint.zig").Graph;
const Id = @import("object.zig").Oid;
const Str = []const u8;
const eq = @import("transport.zig").eq;
const Set = std.AutoHashMapUnmanaged(Id, usize);

fn alternates(g: *Graph, need: *Set) !void {
    const raw = try g.read("objects/info/alternates") orelse return;
    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const path = try std.fs.path.resolve(g.c.gpa, &.{ @import("attr.zig").commonPath(g.r), "objects", line, "pack" });
        var dir = try std.Io.Dir.cwd().openDir(g.c.io, path, .{ .iterate = true });
        defer dir.close(g.c.io);
        var it = dir.iterate();
        while (try it.next(g.c.io)) |f| {
            if (!std.mem.endsWith(u8, f.name, ".idx")) continue;
            const idx = try g.r.pack_cache.idx.load(dir, g.c.io, f.name, g.r.algo);
            try dir.access(g.c.io, g.fmt("{s}.pack", .{f.name[0 .. f.name.len - 4]}), .{});
            for (idx.rows) |row| _ = need.remove(row.id);
        }
    }
}

pub fn run(g: *Graph, args: []const [:0]const u8) !void {
    const c = g.c;
    var all = false;
    var alt = false;
    var verbose = false;
    var allow = false;
    for (args) |arg| {
        if (eq(arg, "--all")) all = true else if (eq(arg, "--alt-odb")) alt = true else if (eq(arg, "--verbose")) verbose = true else if (eq(arg, "--i-still-use-this")) allow = true;
    }
    if (!allow) {
        try c.err.writeAll("'git pack-redundant' is nominated for removal.\nIf you still use this command, please add an extra\noption, '--i-still-use-this', on the command line\nand let us know you still use it by sending an e-mail\nto <git@vger.kernel.org>.  Thanks.\n");
        c.die("refusing to run without --i-still-use-this", .{});
    }
    try g.inventory();
    const packs = g.packs.items;
    var need: Set = .empty;
    const keep = try c.gpa.alloc(bool, packs.len);
    @memset(keep, true);
    var found = false;
    for (packs, 0..) |p, i| {
        var use = all;
        for (args) |arg| if (!std.mem.startsWith(u8, arg, "-") and std.mem.indexOf(u8, p.base, arg) != null) {
            use = true;
        };
        if (!use) continue;
        keep[i] = false;
        found = true;
        for (p.rows) |row| {
            const n = try need.getOrPut(c.gpa, row.id);
            if (!n.found_existing) n.value_ptr.* = 0;
            n.value_ptr.* += 1;
        }
    }
    if (!found) c.die("Zero packs found!", .{});
    if (alt) try alternates(g, &need);
    if (!(std.Io.File.stdin().isTty(c.io) catch false)) {
        var lines = std.mem.tokenizeScalar(u8, c.readStdin(), '\n');
        while (lines.next()) |line| _ = need.remove(try Id.parseHex(g.r.algo, line));
    }
    for (packs, 0..) |p, i| {
        if (keep[i]) continue;
        for (p.rows) |row| if (need.get(row.id) == 1) {
            keep[i] = true;
            for (p.rows) |r| _ = need.remove(r.id);
            break;
        };
    }
    while (need.count() != 0) {
        var best: usize = 0;
        var most: usize = 0;
        for (packs, 0..) |p, i| {
            if (keep[i]) continue;
            var n: usize = 0;
            for (p.rows) |r| n += @intFromBool(need.contains(r.id));
            if (n > most) {
                most = n;
                best = i;
            }
        }
        if (most == 0) return error.Incomplete;
        keep[best] = true;
        for (packs[best].rows) |r| _ = need.remove(r.id);
    }
    const prefix = if (eq(std.fs.path.basename(g.r.path), ".git")) ".git/" else "./";
    for (packs, keep) |p, retained| {
        if (!retained) try c.out.print("{s}{s}.idx\n{s}{s}.pack\n", .{ prefix, p.base, prefix, p.base }) else if (verbose) try c.err.print("{s}{s}.pack\n", .{ prefix, p.base });
    }
}
