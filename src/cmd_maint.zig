const std = @import("std");
const m = @import("maint.zig");
const Graph = m.Graph;
const eq = m.eq;
const starts = m.starts;
const Str = []const u8;
const Args = []const [:0]const u8;
const Ctx = @import("main.zig").Ctx;
const refs = @import("refs.zig");
const write = @import("pack_write.zig");
const index = @import("index.zig");
const Command = enum { stash, fsck, reflog, prune, @"prune-packed", repack, gc, @"pack-refs" };
pub fn handles(cmd: Str) bool {
    return std.meta.stringToEnum(Command, cmd) != null;
}
pub fn run(c: *Ctx, cmd: Str, args: Args) void {
    var r = c.openRepo();
    defer r.deinit();
    var g: Graph = .{ .c = c, .r = &r };
    execute(&g, std.meta.stringToEnum(Command, cmd).?, args) catch |e| switch (e) {
        error.NoMatch => c.exit(1),
        error.Reported => c.exit(128),
        else => c.die("{s}: {t}", .{ cmd, e }),
    };
}

pub fn expire(c: *Ctx, s: Str) !u64 {
    if (eq(s, "now") or eq(s, "all")) return std.math.maxInt(u64);
    if (eq(s, "never") or eq(s, "false")) return 0;
    var it = std.mem.tokenizeAny(u8, s, ". ");
    const n = try std.fmt.parseInt(u64, it.next() orelse return error.BadDate, 10);
    const unit = it.next() orelse return n;
    if (it.next()) |ago| if (!eq(ago, "ago") or it.next() != null) return error.BadDate;
    for ([_]Str{ "second", "minute", "hour", "day", "week", "month", "year" }, [_]u64{ 1, 60, 3600, 86400, 604800, 2592000, 31536000 }) |name, seconds| {
        if (eq(unit, name) or (std.mem.endsWith(u8, unit, "s") and eq(unit[0 .. unit.len - 1], name))) return @import("log_date.zig").now(c) -| n *| seconds;
    }
    return error.BadDate;
}
pub fn lock(g: *Graph, name: Str) !index.Lock {
    const root = if (g.r.common) |c| c.path else g.r.path;
    const path = g.fmt("{s}/{s}", .{ root, name });
    return index.Lock.acquire(g.c.io, g.fmt("{s}.lock", .{path}), path);
}
fn packRefs(g: *Graph, all: bool, prune: bool) !void {
    const io = g.c.io;
    var l = try lock(g, "packed-refs");
    defer l.deinit(io);
    var s: refs.Store = .{ .repo = g.r };
    const old = try s.pack();
    const list = try s.list();
    var out: std.Io.Writer.Allocating = .init(g.c.gpa);
    try out.writer.writeAll("# pack-refs with: peeled fully-peeled sorted \n");
    for (list) |ref| {
        if (!@import("refs_worktree.zig").sharedRef(ref.name)) continue;
        if (ref.value.target != null or (!all and !starts(ref.name, "refs/tags/") and !old.contains(ref.name))) continue;
        const id = ref.value.oid orelse return error.BadRef;
        const peeled = try refs.peel(g.r, id, null);
        try out.writer.print("{x} {s}\n", .{ id.bytes(), ref.name });
        if (!id.eql(peeled)) try out.writer.print("^{x}\n", .{peeled.bytes()});
    }
    try l.commit(io, out.written());
    if (!prune) return;
    for (list) |ref| {
        if (ref.value.target != null or !@import("refs_worktree.zig").sharedRef(ref.name) or (!all and !starts(ref.name, "refs/tags/") and !old.contains(ref.name))) continue;
        const data = (try g.read(ref.name)) orelse continue;
        var guard = try lock(g, ref.name);
        defer guard.deinit(io);
        const current = (try g.read(ref.name)) orelse continue;
        if (!eq(data, current)) continue;
        const id = @import("object.zig").Oid.parseHex(g.r.algo, std.mem.trimEnd(u8, current, "\n")) catch continue;
        if (id.eql(ref.value.oid.?)) try g.r.commonDir().deleteFile(io, ref.name);
    }
}
pub fn writePack(g: *Graph, ids: Str, aggressive: bool, prefix: Str) !struct { base: Str, pack: @import("pack.zig").Pack } {
    const a = g.c.gpa;
    const io = g.c.io;
    const dir = g.r.commonDir();
    const data = try write.encode(g.r, ids, .{ .ofs = true, .window = if (aggressive) 250 else 10 });
    defer data.close();
    const p = try data.scan(a, g.r.pack_cache.bases.limit);
    const pi = @import("pack_index.zig");
    const files = try pi.build(a, p, .{});
    try (try pi.parse(a, g.r.algo, files.idx)).verify(p);
    const base = g.fmt("objects/pack/{s}-{x}", .{ prefix, p.sum.bytes() });
    try dir.createDirPath(io, "objects/pack");
    try write.publish(a, io, &.{
        .{ .dir = dir, .path = g.fmt("{s}.pack", .{base}), .source = data },
        .{ .dir = dir, .path = g.fmt("{s}.rev", .{base}), .data = files.rev },
        .{ .dir = dir, .path = g.fmt("{s}.idx", .{base}), .data = files.idx },
    });
    return .{ .base = base, .pack = p };
}
fn repack(g: *Graph, all: bool, remove: bool, quiet: bool, aggressive: bool, loosen: bool) !void {
    var out: std.Io.Writer.Allocating = .init(g.c.gpa);
    for (g.nodes.keys(), g.nodes.values()) |id, n| {
        if (if (all) n.live and !n.kept else n.loose != null and !n.in_pack) try out.writer.print("{x}\n", .{id.bytes()});
    }
    if (out.written().len == 0) {
        if (!quiet) try g.c.out.writeAll("Nothing new to pack.\n");
        return;
    }
    const result = try writePack(g, out.written(), aggressive, "pack");
    const p = result.pack;
    const base = result.base;
    const a = g.c.gpa;
    const io = g.c.io;
    const dir = g.r.commonDir();
    if (!remove) return;
    for (p.entries) |e| g.nodes.getPtr(e.id).?.in_pack = true;
    // -Ad preserves excluded objects as loose copies. All copies must
    // exist before retiring any pack, even if several packs overlap.
    if (loosen) for (g.nodes.keys(), g.nodes.values()) |id, *n| {
        if (!n.in_pack or n.kept or n.live) continue;
        const obj = try g.r.readObject(&id);
        if (n.loose == null) {
            var buf: [64]u8 = undefined;
            const hex = id.hex(&buf);
            const fanout = g.fmt("objects/{s}", .{hex[0..2]});
            try dir.createDirPath(io, fanout);
            const path = g.fmt("{s}/{s}", .{ fanout, hex[2..] });
            try write.publish(a, io, &.{.{ .dir = dir, .path = path, .data = try @import("object.zig").deflate(a, obj.kind, obj.data), .exclusive = true }});
            n.loose = path;
        }
        n.in_pack = false;
    };
    // Never retire an archive unless every entry has another copy.
    outer: for (g.packs.items) |old| {
        if (eq(old.base, base)) continue;
        for (old.rows) |row| {
            const n = g.nodes.get(row.id).?;
            if (!p.by_id.contains(row.id) and !n.kept and !(loosen and n.loose != null)) continue :outer;
        }
        for ([_]Str{ ".keep", ".promisor", ".mtimes" }) |ext| if (try g.read(g.fmt("{s}{s}", .{ old.base, ext })) != null) continue :outer;
        for ([_]Str{ ".idx", ".rev", ".bitmap", ".pack" }) |ext| dir.deleteFile(io, g.fmt("{s}{s}", .{ old.base, ext })) catch |e| if (e != error.FileNotFound) return e;
    }
}
pub fn execute(g: *Graph, cmd: Command, args: Args) !void {
    const cfg = try refs.readConfig(g.r);
    if (cmd == .stash) return @import("stash.zig").run(g, args);
    if (cmd == .fsck) return @import("fsck.zig").run(g, args);
    if (cmd == .reflog) return @import("maint_log.zig").run(g, args);
    var server = refs.boolean(cfg.get("repack", "updateserverinfo"), true);
    var loosen = false;
    var all = cmd == .gc;
    var remove = cmd == .gc or cmd == .@"pack-refs";
    var dry = false;
    var verbose = false;
    var quiet = cmd == .gc;
    var aggressive = false;
    var auto = false;
    var date: Str = if (cmd == .gc) cfg.get("gc", "pruneexpire") orelse "2.weeks.ago" else "now";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        switch (cmd) {
            .@"pack-refs" => if (eq(arg, "--all")) {
                all = true;
            } else if (eq(arg, "--no-prune")) {
                remove = false;
            } else if (!eq(arg, "--prune")) return error.BadOption,
            .repack => {
                if (eq(arg, "--quiet")) {
                    quiet = true;
                    continue;
                }
                if (!starts(arg, "-")) return error.BadOption;
                for (arg[1..]) |ch| switch (ch) {
                    'a', 'A' => {
                        all = true;
                        loosen = ch == 'A';
                    },
                    'd' => remove = true,
                    'q' => quiet = true,
                    'n' => server = false,
                    'f', 'l' => {},
                    else => return error.BadOption,
                };
            },
            .gc => if (eq(arg, "--auto")) {
                auto = true;
            } else if (eq(arg, "--aggressive")) {
                aggressive = true;
            } else if (eq(arg, "--no-prune")) {
                date = "never";
            } else if (starts(arg, "--prune=")) {
                date = arg[8..];
            } else if (!eq(arg, "--prune") and !eq(arg, "--no-cruft") and !eq(arg, "--quiet") and !eq(arg, "-q")) return error.BadOption,
            else => if (eq(arg, "-n") or eq(arg, "--dry-run")) {
                dry = true;
            } else if (eq(arg, "-v") or eq(arg, "--verbose")) {
                verbose = true;
            } else if (eq(arg, "-q") or eq(arg, "--quiet") or eq(arg, "--no-progress")) {} else if (cmd == .prune) {
                if (eq(arg, "--expire")) {
                    if (i + 1 >= args.len) g.c.die("option 'expire' requires a value", .{});
                    i += 1;
                    date = args[i];
                } else if (starts(arg, "--expire=")) {
                    date = arg[9..];
                } else if (eq(arg, "--no-expire")) {
                    date = "now";
                } else if (eq(arg, "--")) continue else if (!starts(arg, "-")) try g.mark(try refs.resolve(g.r, arg, null)) else return error.BadOption;
            } else return error.BadOption,
        }
    }
    if (cmd == .@"pack-refs") return packRefs(g, all, remove);
    const cutoff = expire(g.c, date) catch g.c.die("malformed expiration date '{s}'", .{date});
    try g.inventory();
    if (auto) {
        const limit = try std.fmt.parseInt(usize, cfg.get("gc", "auto") orelse "6700", 10);
        const packs = try std.fmt.parseInt(usize, cfg.get("gc", "autopacklimit") orelse "50", 10);
        var sample: usize = 0;
        for (g.nodes.values()) |n| if (n.loose) |path| {
            if (starts(path, "objects/17/")) sample += 1;
        };
        if (limit == 0 or (sample <= (limit +| 255) / 256 and (packs == 0 or g.packs.items.len <= packs))) return;
        const hooks = @import("sign_hooks.zig");
        var state = try hooks.state(g.c, g.r, cfg, false);
        if (try hooks.run(&state, "pre-auto-gc", &.{}, .{}) != 0) return;
    }
    if (cmd == .gc) {
        var logs: Graph = .{ .r = g.r, .c = g.c };
        try @import("maint_log.zig").run(&logs, &.{ "expire", "--all" });
    }
    if (cmd != .@"prune-packed") {
        try g.roots(true);
        try g.walk();
    }
    if (cmd == .gc and refs.boolean(cfg.get("gc", "packrefs"), true)) try packRefs(g, true, true);
    if (cmd == .gc or cmd == .repack) {
        try repack(g, all, remove, quiet, aggressive, loosen or (cmd == .gc and cutoff == std.math.maxInt(u64)));
        if (server) try serverInfo(g, true);
        if (!remove) return;
    }
    const sweep = cmd == .prune or cmd == .gc;
    const d = g.r.commonDir();
    const io = g.c.io;
    if (sweep and cutoff != std.math.maxInt(u64)) {
        for (g.nodes.keys(), g.nodes.values()) |id, n| if (n.loose) |path| {
            if (@divFloor((try d.statFile(io, path, .{})).mtime.nanoseconds, std.time.ns_per_s) > cutoff) try g.mark(id);
        };
        try g.walk();
    }
    for (g.nodes.keys(), g.nodes.values()) |id, n| {
        const path = n.loose orelse continue;
        if (sweep and !n.live) {
            if (dry or verbose) try g.c.out.print("{x} {t}\n", .{ id.bytes(), (try g.r.readObject(&id)).kind });
        } else if (n.in_pack) {
            if (dry) try g.c.out.print("rm -f .git/{s}\n", .{path});
        } else continue;
        if (!dry) try d.deleteFile(io, path);
    }
}

pub fn serverInfo(g: *Graph, force: bool) !void {
    const io = g.c.io;
    const d = g.r.commonDir();
    var s: refs.Store = .{ .repo = g.r };
    var out: std.Io.Writer.Allocating = .init(g.c.gpa);
    for (try s.list()) |ref| {
        const id = ref.value.oid orelse return error.InvalidRef;
        try out.writer.print("{x}\t{s}\n", .{ id.bytes(), ref.name });
        const target = try refs.peel(g.r, id, null);
        if (!target.eql(id)) try out.writer.print("{x}\t{s}^{{}}\n", .{ target.bytes(), ref.name });
    }
    try d.createDirPath(io, "info");
    if (force or !eq((try g.read("info/refs")) orelse "\x00", out.written())) {
        var l = try lock(g, "info/refs");
        defer l.deinit(io);
        try l.commit(io, out.written());
    }
    var names: std.Io.Writer.Allocating = .init(g.c.gpa);
    var dir = d.openDir(io, "objects/pack", .{ .iterate = true }) catch |e| if (e == error.FileNotFound) return else return e;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |f| if (std.mem.endsWith(u8, f.name, ".pack")) try names.writer.print("P {s}\n", .{f.name});
    try names.writer.writeByte('\n');
    try d.createDirPath(io, "objects/info");
    if (!force and eq((try g.read("objects/info/packs")) orelse "", names.written())) return;
    var info = try lock(g, "objects/info/packs");
    defer info.deinit(io);
    try info.commit(io, names.written());
}
