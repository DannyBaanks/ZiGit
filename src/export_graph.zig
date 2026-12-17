//! Single-file commit graphs. Compute generations in ancestry order, then
//! translate parent links to positions in the sorted object-name table.
const std = @import("std");
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;
const refs = @import("refs.zig");
const log = @import("log.zig");
const stream = @import("pack_stream.zig");
const tr = @import("transport.zig");
const fmt = tr.fmt;
const eq = tr.eq;
const Str = []const u8;
const Buffer = std.Io.Writer.Allocating;
const high = 0x80000000;
const none = 0x70000000;
const path = "objects/info/commit-graph";
const Chunks = struct {
    OIDF: Str = "",
    OIDL: Str = "",
    CDAT: Str = "",
    GDA2: Str = "",
    GDO2: Str = "",
    EDGE: Str = "",
};
const Entry = struct {
    rec: *const log.Record,
    level: u32 = 1,
    corrected: u64,
    fn less(_: void, a: Entry, b: Entry) bool {
        return mem.lessThan(u8, a.rec.oid.bytes(), b.rec.oid.bytes());
    }
};
fn reject(c: *Ctx, comptime msg: Str, args: anytype) error{Rejected} {
    c.err.print("error: " ++ msg ++ "\n", args) catch {};
    return error.Rejected;
}
fn word(data: Str, at: usize) u32 {
    return mem.readInt(u32, data[at..][0..4], .big);
}

fn build(c: *Ctx, walk: *log.Walker, v2: bool) !Chunks {
    const records = walk.walk(.{ .order = .topo, .reverse = true }) catch return reject(c, "unable to parse commit", .{});
    if (records.len >= none) return error.TooManyCommits;
    var pos: std.AutoHashMapUnmanaged(Oid, u32) = .empty;
    const rows = try c.gpa.alloc(Entry, records.len);
    var counts = [_]u32{0} ** 256;
    for (records, rows, 0..) |rec, *row, i| {
        row.* = .{ .rec = rec, .corrected = @max(1, rec.time) };
        for (rec.parents) |id| {
            const parent = rows[pos.get(id) orelse return error.InvalidParent];
            row.level = @min(0x3fffffff, @max(row.level, parent.level + 1));
            row.corrected = @max(row.corrected, parent.corrected +| 1);
        }
        try pos.put(c.gpa, rec.oid, @intCast(i));
        counts[rec.oid.raw[0]] += 1;
    }
    mem.sortUnstable(Entry, rows, {}, Entry.less);
    for (rows, 0..) |row, i| pos.getPtr(row.rec.oid).?.* = @intCast(i);
    var fan: Buffer = .init(c.gpa);
    var ids: Buffer = .init(c.gpa);
    var data: Buffer = .init(c.gpa);
    var gen: Buffer = .init(c.gpa);
    var overflow: Buffer = .init(c.gpa);
    var edge: Buffer = .init(c.gpa);
    var total: u32 = 0;
    for (counts) |n| {
        total += n;
        try fan.writer.writeInt(u32, total, .big);
    }
    for (rows) |row| {
        const rec = row.rec;
        try ids.writer.writeAll(rec.oid.bytes());
        try data.writer.writeAll(rec.tree.bytes());
        const ps = rec.parents;
        try data.writer.writeInt(u32, if (ps.len == 0) none else pos.get(ps[0]).?, .big);
        if (ps.len > 2) {
            try data.writer.writeInt(u32, high | try index(edge.written().len / 4), .big);
            for (ps[1..], 2..) |id, end| {
                const flag: u32 = if (end == ps.len) high else 0;
                try edge.writer.writeInt(u32, flag | pos.get(id).?, .big);
            }
        } else try data.writer.writeInt(u32, if (ps.len < 2) none else pos.get(ps[1]).?, .big);
        try data.writer.writeInt(u32, (row.level << 2) | @as(u32, @intCast((rec.time >> 32) & 3)), .big);
        try data.writer.writeInt(u32, @truncate(rec.time), .big);
        if (v2) {
            const offset = row.corrected - rec.time;
            if (offset >= high) {
                try gen.writer.writeInt(u32, high | try index(overflow.written().len / 8), .big);
                try overflow.writer.writeInt(u64, offset, .big);
            } else try gen.writer.writeInt(u32, @intCast(offset), .big);
        }
    }
    return .{ .OIDF = fan.written(), .OIDL = ids.written(), .CDAT = data.written(), .GDA2 = gen.written(), .GDO2 = overflow.written(), .EDGE = edge.written() };
}
fn index(n: usize) !u32 {
    if (n >= high) return error.TooManyEdges;
    return @intCast(n);
}
fn hashVersion(r: *const Repo) u8 {
    return if (r.algo == .sha1) 1 else 2;
}
fn encode(c: *Ctx, r: *Repo, chunks: Chunks) !Str {
    var buf: Buffer = .init(c.gpa);
    const w = &buf.writer;
    const fields = std.meta.fields(Chunks);
    var count: u8 = 0;
    inline for (fields) |f| {
        if (@field(chunks, f.name).len != 0) count += 1;
    }
    try w.writeAll("CGPH\x01");
    try w.writeAll(&.{ hashVersion(r), count, 0 });
    var off: u64 = 8 + 12 * (count + 1);
    inline for (fields) |f| {
        const chunk = @field(chunks, f.name);
        if (chunk.len > 0) {
            try w.writeAll(f.name);
            try w.writeInt(u64, off, .big);
            off += chunk.len;
        }
    }
    try w.writeInt(u32, 0, .big);
    try w.writeInt(u64, off, .big);
    inline for (fields) |f| try w.writeAll(@field(chunks, f.name));
    var hash = stream.Hash.init(r.algo);
    hash.update(buf.written());
    try w.writeAll(hash.finish().bytes());
    return buf.written();
}

pub fn parse(c: *Ctx, r: *const Repo, raw: Str) !Chunks {
    const h = r.algo.len();
    if (raw.len < 8 + 4 * 12 + 1024 + h) return reject(c, "commit-graph file is too small", .{});
    if (!tr.starts(raw, "CGPH")) return reject(c, "commit-graph signature is invalid", .{});
    if (raw[4] != 1) return reject(c, "commit-graph version {d} does not match version 1", .{raw[4]});
    if (raw[5] != hashVersion(r)) return reject(c, "commit-graph hash version {d} does not match version {d}", .{ raw[5], hashVersion(r) });
    if (raw[7] != 0) return error.SplitGraph;
    const count: usize = raw[6];
    const table = 8 + 12 * (count + 1);
    if (table > raw.len - h) return reject(c, "commit-graph file is too small to hold {d} chunks", .{count});
    if (word(raw, table - 12) != 0) return reject(c, "final chunk has non-zero id", .{});
    var chunks: Chunks = .{};
    for (0..count) |i| {
        const p = 8 + i * 12;
        const from = mem.readInt(u64, raw[p + 4 ..][0..8], .big);
        const to = mem.readInt(u64, raw[p + 16 ..][0..8], .big);
        if (from < table or to < from or to > raw.len - h) return reject(c, "invalid chunk offset", .{});
        inline for (std.meta.fields(Chunks)) |f| {
            if (eq(f.name, raw[p .. p + 4])) {
                if (@field(chunks, f.name).len > 0) return reject(c, "duplicate chunk", .{});
                @field(chunks, f.name) = raw[@intCast(from)..@intCast(to)];
            }
        }
    }
    if (chunks.OIDF.len != 1024) return reject(c, "commit-graph is missing the OID Fanout chunk", .{});
    if (chunks.OIDL.len == 0) return reject(c, "commit-graph is missing the OID Lookup chunk", .{});
    if (chunks.CDAT.len == 0) return reject(c, "commit-graph is missing the Commit Data chunk", .{});
    const n: usize = word(chunks.OIDF, 1020);
    if (chunks.OIDL.len % h != 0 or chunks.OIDL.len / h != n) return reject(c, "commit-graph oid table and fanout disagree on size", .{});
    if (chunks.CDAT.len != n * (h + 16)) return reject(c, "commit-graph commit data chunk is wrong size", .{});
    for (1..n) |i| {
        if (!mem.lessThan(u8, chunks.OIDL[(i - 1) * h .. i * h], chunks.OIDL[i * h ..][0..h])) return reject(c, "incorrect OID order", .{});
    }
    return chunks;
}

fn check(c: *Ctx, walk: *log.Walker, raw: Str, input: Chunks) !void {
    const h = walk.repo.algo.len();
    const n = input.OIDL.len / h;
    const expected = try build(c, walk, input.GDA2.len != 0);
    if (!eq(input.OIDL, expected.OIDL)) return reject(c, "parent missing from commit graph", .{});
    if (!eq(input.OIDF, expected.OIDF)) return reject(c, "incorrect fanout value", .{});
    var zero = false;
    var nonzero = false;
    for (0..n) |i| {
        if (word(input.CDAT, i * (h + 16) + h + 8) >> 2 == 0) zero = true else nonzero = true;
    }
    if (zero and nonzero) return reject(c, "commit-graph has both zero and non-zero generations", .{});
    for (0..n) |i| {
        const at = i * (h + 16);
        const actual = input.CDAT[at..];
        const want = expected.CDAT[at..];
        if (!eq(actual[0..h], want[0..h])) return reject(c, "incorrect root tree OID for commit {x}", .{input.OIDL[i * h ..][0..h]});
        for ([_]usize{ h, h + 4 }) |p| {
            const a = word(actual, p);
            const b = word(want, p);
            if (a == b) continue;
            if (a >= n and a != none) return reject(c, "invalid parent", .{});
            if (b == none) return reject(c, "commit-graph parent list is too long", .{});
            return reject(c, "incorrect commit-graph parent for {x}", .{input.OIDL[i * h ..][0..h]});
        }
        if (!zero and word(actual, h + 8) >> 2 != word(want, h + 8) >> 2) return reject(c, "incorrect generation for commit {x}", .{input.OIDL[i * h ..][0..h]});
        if (word(actual, h + 8) & 3 != word(want, h + 8) & 3 or word(actual, h + 12) != word(want, h + 12)) return reject(c, "incorrect commit date", .{});
    }
    if (!eq(input.EDGE, expected.EDGE)) return reject(c, "invalid parent in extra edges", .{});
    if (!eq(input.GDA2, expected.GDA2) or !eq(input.GDO2, expected.GDO2)) return reject(c, "incorrect corrected commit date", .{});
    var hash = stream.Hash.init(walk.repo.algo);
    hash.update(raw[0 .. raw.len - h]);
    if (!eq(raw[raw.len - h ..], hash.finish().bytes())) {
        try c.err.writeAll("the commit-graph file has incorrect checksum and is likely corrupt\n");
        c.exit(2);
    }
}

fn addPack(c: *Ctx, walk: *log.Walker, name: Str) !void {
    const r = walk.repo;
    const root = r.commonDir();
    if (!mem.endsWith(u8, name, ".idx") or mem.indexOfScalar(u8, name, '/') != null) return error.BadName;
    const data = try root.readFileAlloc(c.io, fmt(c, "objects/pack/{s}", .{name}), c.gpa, .unlimited);
    const idx = try @import("pack_index.zig").parse(c.gpa, r.algo, data);
    const pack = try root.openFile(c.io, fmt(c, "objects/pack/{s}.pack", .{name[0 .. name.len - 4]}), .{});
    defer pack.close(c.io);
    var buf: [4096]u8 = undefined;
    var reader = pack.reader(c.io, &buf);
    for (idx.rows) |row| {
        var at = row.offset;
        for (0..@import("pack.zig").max_depth + 1) |_| {
            try reader.seekTo(at);
            const header = try stream.header(&reader.interface, r.algo, at);
            if (header.kind) |kind| {
                if (kind == .commit) try walk.include(row.id);
                break;
            }
            at = header.ofs orelse try idx.offsetOf(header.ref.?);
        } else return error.TooDeep;
    }
}

const Input = enum { packs, reachable, commits, selected };
pub fn run(c: *Ctx, args: []const [:0]const u8) !void {
    const usage = "git commit-graph <subcommand> [<options>]";
    if (args.len == 0) c.usage(usage);
    const verify = eq(args[0], "verify");
    if (!verify and !eq(args[0], "write")) {
        try c.err.print("error: unknown subcommand: `{s}'\n", .{args[0]});
        c.usage(usage);
    }
    var r = c.openRepo();
    defer r.deinit();
    const dir = r.commonDir();
    const root = fmt(c, "{s}/objects", .{@import("attr.zig").commonPath(&r)});
    var mode: Input = .packs;
    var append = false;
    var progress = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--progress") or eq(arg, "--no-progress")) {
            progress = eq(arg, "--progress");
        } else if (eq(arg, "--object-dir") or tr.starts(arg, "--object-dir=")) {
            const objdir = if (arg.len > 12) arg[13..] else blk: {
                i += 1;
                if (i == args.len) c.usage(usage);
                break :blk args[i];
            };
            const cwd = std.Io.Dir.cwd();
            const actual = cwd.realPathFileAlloc(c.io, objdir, c.gpa) catch c.die("could not find object directory matching {s}", .{objdir});
            if (!eq(actual, try cwd.realPathFileAlloc(c.io, root, c.gpa))) c.die("could not find object directory matching {s}", .{objdir});
        } else if (verify) {
            if (!eq(arg, "--shallow")) c.usage(usage);
        } else if (eq(arg, "--append")) append = true else if (eq(arg, "--no-changed-paths") or eq(arg, "--no-split")) continue else {
            const selected: Input = if (eq(arg, "--reachable")) .reachable else if (eq(arg, "--stdin-commits")) .commits else if (eq(arg, "--stdin-packs")) .selected else c.usage(usage);
            if (mode != .packs and mode != selected) c.die("use at most one of --reachable, --stdin-commits, or --stdin-packs", .{});
            mode = selected;
        }
    }
    var g: @import("maint.zig").Graph = .{ .c = c, .r = &r };
    var walk = log.Walker{ .repo = &r };
    if (verify or append) {
        const raw = g.read(path) catch return reject(c, "Could not open {s}", .{path});
        if (raw) |bytes| {
            const chunks = try parse(c, &r, bytes);
            const h = r.algo.len();
            for (0..chunks.OIDL.len / h) |j| {
                const id = Oid.fromBytes(r.algo, chunks.OIDL[j * h ..][0..h]);
                walk.include(id) catch return reject(c, "failed to parse commit {x} from object database", .{id.bytes()});
            }
            if (verify) {
                if (progress) try c.err.print("Verifying commits in commit graph: {d}, done.\n", .{chunks.OIDL.len / h});
                return check(c, &walk, bytes, chunks);
            }
        } else if (verify) {
            dir.access(c.io, "objects/info/commit-graphs/commit-graph-chain", .{}) catch return;
            return error.SplitGraph;
        }
    }
    if (((try g.read("shallow")) orelse @as(Str, "")).len > 0 or ((try g.read("info/grafts")) orelse @as(Str, "")).len > 0) return;
    switch (mode) {
        .reachable => {
            var store = refs.Store{ .repo = &r };
            for (try store.list()) |ref| {
                if (tr.starts(ref.name, "refs/replace/")) continue;
                const id = refs.peel(&r, ref.value.oid orelse continue, .commit) catch |e| if (e == error.WrongType) continue else return e;
                try walk.include(id);
            }
        },
        .packs => {
            var dirpack = dir.openDir(c.io, "objects/pack", .{ .iterate = true }) catch |e| if (e == error.FileNotFound) return else return e;
            defer dirpack.close(c.io);
            var it = dirpack.iterate();
            while (try it.next(c.io)) |file| {
                if (mem.endsWith(u8, file.name, ".idx")) try addPack(c, &walk, file.name);
            }
        },
        .selected, .commits => {
            var lines = mem.splitScalar(u8, mem.trimEnd(u8, c.readStdin(), "\n"), '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                if (mode == .selected) {
                    addPack(c, &walk, line) catch return reject(c, "error adding pack {s}/pack/{s}", .{ root, line });
                } else {
                    const id = Oid.parseHex(r.algo, line) catch return reject(c, "unexpected non-hex object ID: {s}", .{line});
                    const commit = refs.peel(&r, id, .commit) catch |e| if (e == error.WrongType) continue else return reject(c, "invalid object: {s}", .{line});
                    try walk.include(commit);
                }
            }
        },
    }
    if (progress) try c.err.print("Collecting commits from {s}: {d}, done.\n", .{ if (mode == .commits) @as(Str, "input") else "repository", walk.tips.items.len });
    if (walk.tips.items.len == 0) return;
    const cfg = try @import("cmd_config.zig").read(c, &r);
    const chunks = try build(c, &walk, !eq(cfg.get("commitgraph", "generationversion") orelse "2", "1"));
    const data = try encode(c, &r, chunks);
    try dir.createDirPath(c.io, "objects/info");
    var lock = try @import("cmd_maint.zig").lock(&g, path);
    defer lock.deinit(c.io);
    try lock.file.setPermissions(c.io, @import("repo.zig").permissionsFromMode(0o444));
    try lock.commit(c.io, data);
}
