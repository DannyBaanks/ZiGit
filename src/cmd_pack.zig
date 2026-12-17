const Source = @import("pack_stream.zig").Source;
const std = @import("std");
const o = @import("object.zig");
const pack = @import("pack.zig");
const index = @import("pack_index.zig");
const write = @import("pack_write.zig");
const refs = @import("refs.zig");
const repo_mod = @import("repo.zig");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const Args = []const [:0]const u8;
const Dir = std.Io.Dir;
const Command = enum { @"show-index", @"verify-pack", @"index-pack", @"unpack-objects", @"pack-objects", @"count-objects" };
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
fn ends(x: Str, y: Str) bool {
    return std.mem.endsWith(u8, x, y);
}
fn starts(x: Str, y: Str) bool {
    return std.mem.startsWith(u8, x, y);
}
fn suffix(c: *Ctx, path: Str, ext: Str) !Str {
    const n = if (ends(path, ".idx")) path.len - 4 else if (ends(path, ".pack")) path.len - 5 else path.len;
    return std.fmt.allocPrint(c.gpa, "{s}.{s}", .{ path[0..n], ext });
}
fn stdin(c: *Ctx) !Str {
    var buf: [4096]u8 = undefined;
    var r = std.Io.File.stdin().readerStreaming(c.io, &buf);
    return r.interface.allocRemaining(c.gpa, .unlimited);
}
fn show(c: *Ctx, algo: o.Algo) !void {
    const idx = try index.parse(c.gpa, algo, try stdin(c));
    for (idx.rows) |row| {
        try c.out.print("{d} {x}", .{ row.offset, row.id.bytes() });
        if (row.crc) |crc| try c.out.print(" ({x:0>8})", .{crc});
        try c.out.writeByte('\n');
    }
}
const Mode = enum { quiet, verbose, stats };
fn verify(c: *Ctx, algo: o.Algo, path: Str, mode: Mode, limit: usize) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const idx = try index.parse(a, algo, try Dir.cwd().readFileAlloc(c.io, try suffix(c, path, "idx"), a, .unlimited));
    const src = try Source.open(c.io, Dir.cwd(), path, algo);
    defer src.close();
    const p = try src.scan(a, limit);
    try idx.verify(p);
    if (mode == .quiet) return;
    var histogram = [_]usize{0} ** (pack.max_depth + 1);
    for (p.entries) |e| {
        histogram[e.depth] += 1;
        if (mode != .verbose) continue;
        try c.out.print("{x} {s:<6} {d} {d} {d}", .{ e.id.bytes(), @tagName(e.kind), e.size, e.length, e.offset });
        if (e.base_id) |base| try c.out.print(" {d} {x}", .{ e.depth, base.bytes() });
        try c.out.writeByte('\n');
    }
    for (histogram, 0..) |n, i| {
        if (n == 0) continue;
        if (i == 0) try c.out.writeAll("non delta: ") else try c.out.print("chain length = {d}: ", .{i});
        try c.out.print("{d} object{s}\n", .{ n, if (n == 1) "" else "s" });
    }
    if (mode == .verbose) try c.out.print("{s}: ok\n", .{path});
}
pub fn handles(cmd: Str) bool {
    return std.meta.stringToEnum(Command, cmd) != null;
}
pub fn run(c: *Ctx, cmd: Str, args: Args) void {
    execute(c, std.meta.stringToEnum(Command, cmd).?, args) catch |e| c.die("{s}: {s}", .{ cmd, @errorName(e) });
}
fn execute(c: *Ctx, cmd: Command, args: Args) !void {
    var failure: repo_mod.OpenFailure = .{};
    var r = repo_mod.open(c.io, c.gpa, c.env, &failure) catch |e| switch (e) {
        error.NotARepository => null,
        else => return e,
    };
    defer if (r) |*repo| repo.deinit();
    var algo: o.Algo = if (r) |repo| repo.algo else .sha1;
    var rev = true;
    if (r) |repo| {
        const cfg = try refs.readConfig(&repo);
        rev = refs.boolean(cfg.get("pack", "writereverseindex"), true);
    }
    var paths: std.ArrayList(Str) = .empty;
    var human = false;
    var mode: Mode = .quiet;
    var input = false;
    var dry = false;
    var check = false;
    var keep: ?Str = null;
    var promisor: ?Str = null;
    var output: ?Str = null;
    var stdout = false;
    var progress = false;
    var fmt: index.Format = .{};
    var opt: write.Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!starts(arg, "-")) {
            try paths.append(c.gpa, arg);
            continue;
        }
        if (starts(arg, "--object-format=") and (cmd == .@"show-index" or cmd == .@"index-pack" or cmd == .@"verify-pack")) {
            algo = std.meta.stringToEnum(o.Algo, arg[16..]) orelse return error.BadFormat;
        } else if ((cmd == .@"pack-objects" or cmd == .@"index-pack") and starts(arg, "--index-version=")) {
            var fields = std.mem.splitScalar(u8, arg[16..], ',');
            fmt.version = try std.fmt.parseInt(u8, fields.next().?, 10);
            if (fmt.version != 1 and fmt.version != 2) return error.BadVersion;
            if (fields.next()) |v| fmt.threshold = try std.fmt.parseInt(u32, v, 0);
            if (fields.next() != null) return error.BadVersion;
        } else switch (cmd) {
            .@"index-pack" => {
                if (eq(arg, "--keep")) keep = "" else if (starts(arg, "--keep=")) keep = arg[7..] else if (starts(arg, "--promisor=")) promisor = arg[11..] else if (eq(arg, "--stdin")) input = true else if (eq(arg, "--verify")) check = true else if (eq(arg, "--rev-index")) rev = true else if (eq(arg, "--no-rev-index")) rev = false else if (eq(arg, "-o") and i + 1 < args.len) {
                    i += 1;
                    output = args[i];
                } else c.usage("index-pack [--stdin] [-o index] [pack]");
            },
            .@"unpack-objects" => {
                if (eq(arg, "-n")) dry = true else if (!eq(arg, "-q")) c.usage("unpack-objects [-n] [-q]");
            },
            .@"verify-pack", .@"count-objects" => {
                if (cmd == .@"count-objects" and (eq(arg, "-H") or eq(arg, "--human-readable") or eq(arg, "-vH") or eq(arg, "-Hv"))) {
                    human = true;
                    if (arg.len == 3) mode = .verbose;
                } else if (eq(arg, "-v") or eq(arg, "--verbose")) mode = .verbose else if (cmd == .@"verify-pack" and (eq(arg, "-s") or eq(arg, "--stat-only"))) mode = .stats else c.usage("invalid option");
            },
            .@"pack-objects" => {
                if (eq(arg, "--stdout")) stdout = true else if (eq(arg, "--delta-base-offset")) opt.ofs = true else if (eq(arg, "--progress")) progress = true else if (starts(arg, "--window=")) opt.window = @intCast(@max(0, try std.fmt.parseInt(i32, arg[9..], 10))) else if (starts(arg, "--depth=")) opt.depth = @intCast(@max(0, try std.fmt.parseInt(i32, arg[8..], 10))) else if (!eq(arg, "-q") and !eq(arg, "--quiet")) c.usage("pack-objects [--stdout | base]");
            },
            else => c.usage("show-index"),
        }
    }
    const limit = if (r) |repo| repo.pack_cache.bases.limit else 96 << 20;
    const n = paths.items.len;
    const path: Str = if (n > 0) paths.items[0] else "";
    switch (cmd) {
        .@"show-index" => {
            if (n != 0) c.usage("show-index");
            return show(c, algo);
        },
        .@"verify-pack" => {
            if (n == 0) c.usage("verify-pack [-v|-s] pack...");
            var bad = false;
            for (paths.items) |name| {
                const file = try suffix(c, name, "pack");
                verify(c, algo, file, mode, limit) catch |e| {
                    try c.err.print("fatal: {s}: {s}\n", .{ file, @errorName(e) });
                    if (mode == .verbose) try c.out.print("{s}: bad\n", .{file});
                    bad = true;
                };
            }
            if (bad) c.exit(1);
            return;
        },
        .@"index-pack" => {
            if (n > 1 or (!input and n == 0) or (input and check)) c.usage("index-pack [--stdin] [pack]");
        },
        .@"pack-objects" => {
            if (n != @as(usize, @intFromBool(!stdout))) c.usage("pack-objects [--stdout | base]");
        },
        else => if (n != 0) c.usage("unexpected argument"),
    }
    if (r == null and (cmd != .@"index-pack" or input)) c.die("not a git repository (or any of the parent directories): .git", .{});
    if (cmd == .@"count-objects") return count(c, &r.?, mode, human);
    if (check) return verify(c, algo, path, .quiet, limit);
    const writing = cmd == .@"pack-objects";
    if (stdout and !progress) return write.send(&r.?, try stdin(c), opt, c.out);
    const pipe = input or cmd == .@"unpack-objects";
    const data = if (writing) try write.encode(&r.?, try stdin(c), opt) else if (pipe) try Source.spool(c.io, r.?.commonDir(), algo) else try Source.open(c.io, Dir.cwd(), path, algo);
    defer data.close();
    if (pipe) {
        var buf: [8192]u8 = undefined;
        var reader = std.Io.File.stdin().readerStreaming(c.io, &buf);
        try data.receive(&reader.interface);
    }
    if (try data.length() < 12 + algo.len()) c.die("early EOF", .{});
    const p = try data.scan(c.gpa, limit);
    if (cmd == .@"index-pack" and r != null and algo == r.?.algo) {
        // Only probe loose files here. Reopening and decoding a resident
        // pack for every entry would be quadratic on re-index.
        for (p.entries, 0..) |e, slot| {
            var buf: [64]u8 = undefined;
            const hex = e.id.hex(&buf);
            var pathbuf: [80]u8 = undefined;
            const loose = try std.fmt.bufPrint(&pathbuf, "objects/{s}/{s}", .{ hex[0..2], hex[2..] });
            r.?.commonDir().access(c.io, loose, .{}) catch continue;
            var reader = r.?;
            reader.gpa = std.heap.smp_allocator;
            const existing = reader.readObject(&e.id) catch |err| switch (err) {
                error.HashMismatch => c.die("SHA1 COLLISION FOUND WITH {s} !", .{hex}),
                else => return err,
            };
            defer existing.deinit(reader.gpa);
            const obj = try p.read(&reader.pack_cache.bases, slot);
            defer obj.deinit(reader.gpa);
            if (existing.kind != e.kind or !eq(existing.data, obj.data)) c.die("SHA1 COLLISION FOUND WITH {s} !", .{hex});
        }
    }
    if (cmd == .@"unpack-objects") {
        var writer = r.?;
        writer.gpa = std.heap.smp_allocator;
        if (!dry) for (p.entries, 0..) |e, slot| {
            if (e.kind == .blob and e.depth == 0 and e.size > @min(16 << 20, writer.pack_cache.big_file)) {
                try data.unpackBlob(&writer, e);
                continue;
            }
            const obj = try p.read(&writer.pack_cache.bases, slot);
            defer obj.deinit(writer.gpa);
            _ = try writer.writeObject(e.kind, obj.data);
        };
        return;
    }
    if (progress) {
        var deltas: usize = 0;
        for (p.entries) |e| {
            if (e.depth > 0) deltas += 1;
        }
        try c.err.print("Total {d} (delta {d}), reused 0 (delta 0), pack-reused 0\n", .{ p.entries.len, deltas });
    }
    if (stdout) return data.copy(c.out);
    const files = try index.build(c.gpa, p, fmt);
    const local = input and n == 0;
    const dir = if (local) r.?.commonDir() else Dir.cwd();
    if (local) try dir.createDirPath(c.io, "objects/pack");
    const name = if (local or writing) try std.fmt.allocPrint(c.gpa, "{s}-{x}.pack", .{ if (local) "objects/pack/pack" else path, p.sum.bytes() }) else path;
    if (!ends(name, ".pack")) return error.BadName;
    const idx = output orelse try suffix(c, name, "idx");
    if (rev and !ends(idx, ".idx")) return error.BadName;
    const dest = if (output != null) Dir.cwd() else dir;
    var list: std.ArrayList(write.Output) = .empty;
    var kept = false;
    if (keep) |msg| {
        const marker = try suffix(c, name, "keep");
        if (dir.access(c.io, marker, .{})) |_| {} else |err| {
            if (err != error.FileNotFound) return err;
            try list.append(c.gpa, .{ .dir = dir, .path = marker, .data = if (msg.len > 0) try std.fmt.allocPrint(c.gpa, "{s}\n", .{msg}) else "" });
            kept = true;
        }
    }
    if (promisor) |msg| try list.append(c.gpa, .{ .dir = dir, .path = try suffix(c, name, "promisor"), .data = try std.fmt.allocPrint(c.gpa, "{s}\n", .{msg}) });
    if (input or writing) try list.append(c.gpa, .{ .dir = dir, .path = name, .source = data, .exclusive = input and !local });
    if (rev) try list.append(c.gpa, .{ .dir = dest, .path = try suffix(c, idx, "rev"), .data = files.rev });
    try list.append(c.gpa, .{ .dir = dest, .path = idx, .data = files.idx });
    write.publish(c.gpa, c.io, list.items) catch |e| {
        if (e == error.PathAlreadyExists and input and !local) c.die("unable to create '{s}': File exists", .{name});
        return e;
    };
    try c.out.print("{s}{x}\n", .{ if (!input) "" else if (kept) "keep\t" else "pack\t", p.sum.bytes() });
}
fn count(c: *Ctx, r: *const repo_mod.Repo, mode: Mode, human: bool) !void {
    var objects = try r.commonDir().openDir(c.io, "objects", .{ .iterate = true });
    defer objects.close(c.io);
    var ids: std.AutoHashMapUnmanaged(o.Oid, void) = .empty;
    var garbage: usize = 0;
    var waste: u64 = 0;
    var packs: usize = 0;
    var entries: usize = 0;
    var bytes: u64 = 0;
    if (mode == .verbose) {
        if (objects.openDir(c.io, "pack", .{ .iterate = true })) |dir| {
            var d = dir;
            defer d.close(c.io);
            var it = d.iterate();
            while (try it.next(c.io)) |file| {
                const ext = std.fs.path.extension(file.name);
                const stem = file.name[0 .. file.name.len - ext.len];
                const why: ?Str = blk: {
                    if (eq(file.name, "multi-pack-index")) continue;
                    for ([_]Str{ ".idx", ".pack", ".keep", ".rev", ".promisor", ".bitmap", ".mtimes" }) |known| {
                        if (!eq(ext, known)) continue;
                        const paired = d.statFile(c.io, try std.fmt.allocPrint(c.gpa, "{s}.pack", .{stem}), .{}) catch null;
                        const indexed = d.statFile(c.io, try std.fmt.allocPrint(c.gpa, "{s}.idx", .{stem}), .{}) catch null;
                        if (indexed == null) break :blk if (paired == null) "no corresponding .idx or .pack" else "no corresponding .idx";
                        if (paired == null) break :blk "no corresponding .pack";
                        break :blk null;
                    }
                    break :blk "garbage found";
                };
                if (why) |reason| {
                    try c.err.print("warning: {s}: .git/objects/pack/{s}\n", .{ reason, file.name });
                    garbage += 1;
                    waste += (try d.statFile(c.io, file.name, .{})).size;
                    continue;
                }
                if (!ends(file.name, ".idx")) continue;
                const data = try d.readFileAlloc(c.io, file.name, c.gpa, .unlimited);
                const idx = index.parse(c.gpa, r.algo, data) catch {
                    try c.err.print("error: index file .git/objects/pack/{s} {s}\n", .{ file.name, if (data.len < 1024) "is too small" else "is corrupt" });
                    continue;
                };
                const st = d.statFile(c.io, try suffix(c, file.name, "pack"), .{}) catch continue;
                bytes += data.len + st.size;
                packs += 1;
                entries += idx.rows.len;
                for (idx.rows) |row| try ids.put(c.gpa, row.id, {});
            }
        } else |_| {}
    }
    var loose: usize = 0;
    var redundant: usize = 0;
    var size: u64 = 0;
    var it = objects.iterate();
    while (try it.next(c.io)) |sub| {
        if (sub.name.len != 2 or sub.kind != .directory) continue;
        var d = try objects.openDir(c.io, sub.name, .{ .iterate = true });
        defer d.close(c.io);
        var inner = d.iterate();
        while (try inner.next(c.io)) |file| {
            if (file.kind != .file or file.name.len + 2 != r.algo.hexLen()) continue;
            var buf: [64]u8 = undefined;
            const id = o.Oid.parseHex(r.algo, try std.fmt.bufPrint(&buf, "{s}{s}", .{ sub.name, file.name })) catch continue;
            loose += 1;
            if (ids.contains(id)) redundant += 1;
            if (@import("builtin").os.tag != .linux) {
                size += (try d.statFile(c.io, file.name, .{ .follow_symlinks = false })).size;
                continue;
            }
            const linux = std.os.linux;
            var st: linux.Statx = undefined;
            if (linux.errno(linux.statx(d.handle, try c.gpa.dupeZ(u8, file.name), linux.AT.SYMLINK_NOFOLLOW, .BASIC_STATS, &st)) != .SUCCESS) return error.StatFailed;
            size += st.blocks * 512;
        }
    }
    const display = @import("maint_size.zig").display;
    const total = try display(c.gpa, size, human);
    if (mode == .quiet) return c.out.print("{d} objects, {s}{s}\n", .{ loose, total, if (human) "" else " kilobytes" });
    try c.out.print("count: {d}\nsize: {s}\nin-pack: {d}\npacks: {d}\nsize-pack: {s}\nprune-packable: {d}\ngarbage: {d}\nsize-garbage: {s}\n", .{ loose, total, entries, packs, try display(c.gpa, bytes, human), redundant, garbage, try display(c.gpa, waste, human) });
}
