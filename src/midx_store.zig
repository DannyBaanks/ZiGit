const std = @import("std");
const mem = std.mem;
const m = @import("midx.zig");
const pi = @import("pack_index.zig");
const Graph = @import("maint.zig").Graph;
const Oid = @import("object.zig").Oid;
const tr = @import("transport.zig");
const eq = tr.eq;
const starts = tr.starts;
const Str = []const u8;
const Args = []const [:0]const u8;
const Dir = std.Io.Dir;
const Options = struct {
    preferred: ?Str = null,
    input: ?Str = null,
    progress: bool = false,
    batch: i64 = 0,
};
fn less(_: void, x: Str, y: Str) bool {
    return mem.lessThan(u8, x, y);
}
fn base(name: Str) Str {
    return name[0 .. name.len - 4];
}
fn contains(list: Str, name: Str) bool {
    var it = mem.tokenizeScalar(u8, list, '\n');
    while (it.next()) |line| if (eq(name, line)) return true;
    return false;
}
fn publish(g: *Graph, dir: Dir, lock: *@import("index.zig").Lock, opt: Options, skip: []const Str) !void {
    const c = g.c;
    const a = c.gpa;
    var names: std.ArrayList(Str) = .empty;
    var it = dir.iterate();
    outer: while (try it.next(c.io)) |f| {
        if (f.kind != .file or !mem.endsWith(u8, f.name, ".idx") or f.name.len <= 4) continue;
        if (opt.input) |list| if (!contains(list, f.name)) continue;
        for (skip) |name| if (eq(name, f.name)) continue :outer;
        try names.append(a, try a.dupe(u8, f.name));
    }
    mem.sort(Str, names.items, {}, less);
    var rows: std.AutoArrayHashMapUnmanaged(Oid, m.Entry) = .empty;
    const ages = try a.alloc(i96, names.items.len);
    var preferred: ?usize = null;
    for (names.items, 0..) |name, i| {
        const idx = try g.r.pack_cache.idx.load(dir, c.io, name, g.r.algo);
        const path = g.fmt("{s}.pack", .{base(name)});
        ages[i] = (try dir.statFile(c.io, path, .{})).mtime.nanoseconds;
        if (opt.preferred) |p| if (eq(name, p) or eq(path, p)) {
            if (idx.rows.len == 0) {
                try c.err.print("error: cannot select preferred pack with no objects: {s}\n", .{name});
                return error.NoPacks;
            }
            preferred = i;
        };
        for (idx.rows) |row| {
            const item = try rows.getOrPut(a, row.id);
            if (item.found_existing) {
                const old = item.value_ptr.pack_id;
                if (preferred == old or (preferred != i and ages[old] >= ages[i])) continue;
            }
            item.value_ptr.* = .{ .id = row.id, .pack_id = i, .offset = row.offset };
        }
    }
    if (opt.preferred != null and preferred == null) try c.err.print("warning: unknown preferred pack: '{s}'\n", .{opt.preferred.?});
    if (rows.count() == 0) {
        try c.err.writeAll("error: no pack files to index.\n");
        return error.NoPacks;
    }
    const entries = rows.values();
    mem.sort(m.Entry, entries, {}, m.Entry.less);
    const bytes = try m.encode(a, g.r.algo, names.items, entries);
    try lock.commit(c.io, bytes);
}
fn verify(g: *Graph, dir: Dir, v: m.View) !void {
    const a = g.c.gpa;
    const io = g.c.io;
    const indexes = try a.alloc(pi.Index, v.names.len);
    for (v.names, indexes) |name, *idx| {
        idx.* = try pi.parse(a, g.r.algo, try dir.readFileAlloc(io, name, a, .unlimited));
        try dir.access(io, g.fmt("{s}.pack", .{base(name)}), .{});
        for (idx.rows) |row| if (v.find(row.id) == null) return error.MissingObject;
    }
    for (0..v.len()) |i| {
        const e = v.entry(i);
        if (try indexes[e.pack_id].offsetOf(e.id) != e.offset) return error.IncorrectOffset;
    }
}
fn protected(g: *Graph, dir: Dir, name: Str) !bool {
    for ([_]Str{ ".keep", ".mtimes", ".promisor" }) |ext| {
        if (dir.access(g.c.io, g.fmt("{s}{s}", .{ base(name), ext }), .{})) |_| return true else |e| if (e != error.FileNotFound) return e;
    }
    return false;
}
fn expire(g: *Graph, dir: Dir, v: m.View, lock: *@import("index.zig").Lock) !void {
    const a = g.c.gpa;
    const used = try a.alloc(bool, v.names.len);
    @memset(used, false);
    for (0..v.len()) |i| used[v.entry(i).pack_id] = true;
    var remove: std.ArrayList(Str) = .empty;
    for (v.names, used) |name, live| {
        if (!live and !try protected(g, dir, name)) try remove.append(a, name);
    }
    if (remove.items.len == 0) return;
    // Verify the surviving copies against actual pack contents before deletion.
    try g.inventory();
    for (v.names, used) |name, live| {
        if (!live) continue;
        const path = g.fmt("objects/pack/{s}", .{base(name)});
        for (g.packs.items) |p| {
            if (eq(p.base, path)) break;
        } else return error.MissingPack;
    }
    try publish(g, dir, lock, .{}, remove.items);
    for (remove.items) |name| {
        if (try protected(g, dir, name)) continue;
        for ([_]Str{ ".idx", ".rev", ".bitmap", ".pack" }) |ext| dir.deleteFile(g.c.io, g.fmt("{s}{s}", .{ base(name), ext })) catch |e| if (e != error.FileNotFound) return e;
    }
}
pub fn run(g: *Graph, args: Args) !void {
    const c = g.c;
    var opt: Options = .{};
    var action: Str = "";
    const common = if (g.r.common) |com| com.path else g.r.path;
    const normal = g.fmt("{s}/objects", .{common});
    var root = normal;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (starts(arg, "--object-dir=")) root = arg[13..] else if (eq(arg, "--object-dir") and i + 1 < args.len) {
            i += 1;
            root = args[i];
        } else if (eq(arg, "--progress")) opt.progress = true else if (eq(arg, "--no-progress")) opt.progress = false else if (eq(arg, "--no-bitmap")) continue else if (eq(arg, "--stdin-packs")) opt.input = c.readStdin() else if (starts(arg, "--preferred-pack=")) opt.preferred = arg[17..] else if (starts(arg, "--batch-size=")) opt.batch = try @import("config.zig").integer(i64, arg[13..]) else if (action.len == 0) action = arg else return error.BadOption;
    }
    const writing = eq(action, "write");
    const checking = eq(action, "verify");
    if (!writing and !checking and !eq(action, "expire") and !eq(action, "repack")) c.usage("git multi-pack-index [<options>] <subcommand>");
    const path = g.fmt("{s}/pack/multi-pack-index", .{root});
    var dir = try Dir.cwd().openDir(c.io, g.fmt("{s}/pack", .{root}), .{ .iterate = true });
    defer dir.close(c.io);
    if (opt.progress) try c.err.print("multi-pack-index {s}\n", .{action});
    var lock = if (!checking) try @import("index.zig").Lock.acquire(c.io, g.fmt("{s}.lock", .{path}), path) else undefined;
    defer if (!checking) lock.deinit(c.io);
    if (writing) {
        if (dir.readFileAlloc(c.io, m.file, c.gpa, .limited(128 << 20))) |old| {
            if (@import("pack.zig").checked(g.r.algo, old)) |_| {} else |_| try c.err.writeAll("warning: multi-pack-index checksum mismatch\n");
        } else |_| {}
        return publish(g, dir, &lock, opt, &.{});
    }
    const raw = dir.readFileAlloc(c.io, m.file, c.gpa, .unlimited) catch |e| if (e == error.FileNotFound) return else return e;
    if (checking) {
        check(g, dir, raw) catch |e| {
            const reason: Str = switch (e) {
                error.BadSignature => "invalid multi-pack-index signature",
                error.BadVersion => "unsupported multi-pack-index version",
                error.BadHash => "invalid hash version",
                error.BadTable => "final chunk has non-zero id",
                error.EarlyEnd => "terminating chunk id appears earlier than expected",
                error.BadChunk => "improper chunk offset(s)",
                error.MissingNames => "required pack-name chunk missing",
                error.BadName => "invalid pack name or pack names out of order",
                error.FileNotFound => "failed to load pack",
                error.BadFanout => "oid fanout out of order",
                error.BadOrder => "oid lookup out of order",
                error.BadPackId => "bad pack-int-id",
                error.BadOffset, error.IncorrectOffset, error.MissingBase => "incorrect object offset",
                error.Checksum => "incorrect checksum",
                else => @errorName(e),
            };
            try c.err.print("error: {s}\n", .{reason});
            return error.InvalidMidx;
        };
        return;
    }
    const v = try m.parse(c.gpa, g.r.algo, raw);
    try verify(g, dir, v);

    const cwd = try std.process.currentPathAlloc(c.io, c.gpa);
    if (!eq(try std.fs.path.resolve(c.gpa, &.{ cwd, root }), normal)) return error.ExternalStore;
    if (eq(action, "expire")) return expire(g, dir, v, &lock);
    if (v.names.len < 2) return;
    if (opt.batch < 0) return error.BadBatch;
    const limit: u64 = @intCast(opt.batch);
    const Candidate = struct {
        id: usize,
        age: i96,
        size: u64,
        fn earlier(_: void, x: @This(), y: @This()) bool {
            return x.age < y.age;
        }
    };
    const counts = try c.gpa.alloc(usize, v.names.len);
    @memset(counts, 0);
    for (0..v.len()) |j| counts[v.entry(j).pack_id] += 1;
    var candidates: std.ArrayList(Candidate) = .empty;
    for (v.names, 0..) |name, j| {
        if (try protected(g, dir, name)) continue;
        const st = try dir.statFile(c.io, g.fmt("{s}.pack", .{base(name)}), .{});
        const idx = try g.r.pack_cache.idx.load(dir, c.io, name, g.r.algo);
        if (idx.rows.len == 0) continue;
        const size: u64 = @intCast(@as(u128, st.size) * counts[j] / idx.rows.len);
        if (limit != 0 and size >= limit) continue;
        try candidates.append(c.gpa, .{ .id = j, .age = st.mtime.nanoseconds, .size = size });
    }
    mem.sort(Candidate, candidates.items, {}, Candidate.earlier);
    @memset(counts, 0);
    var total: u64 = 0;
    var selected: usize = 0;
    for (candidates.items) |p| {
        counts[p.id] = 1;
        selected += 1;
        total +|= p.size;
        if (limit != 0 and total >= limit) break;
    }
    if (selected < 2) return;
    var ids: std.Io.Writer.Allocating = .init(c.gpa);
    for (0..v.len()) |j| if (counts[v.entry(j).pack_id] != 0) try ids.writer.print("{x}\n", .{v.entry(j).id.bytes()});
    const name = try @import("cmd_maint.zig").writePack(g, ids.written(), false, "pack");
    opt.preferred = g.fmt("{s}.idx", .{std.fs.path.basename(name.base)});
    try publish(g, dir, &lock, opt, &.{});
}

fn check(g: *Graph, dir: Dir, raw: Str) !void {
    const h = g.r.algo.len();
    if (raw.len < h) return error.Truncated;
    const v = try m.structure(g.c.gpa, g.r.algo, raw[0 .. raw.len - h]);
    try verify(g, dir, v);
    _ = try @import("pack.zig").checked(g.r.algo, raw);
}
