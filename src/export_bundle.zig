//! Bundle headers surround an ordinary pack. Leave the reader positioned at
//! PACK so clone, fetch and unbundle all use the same disk-backed scanner.
const std = @import("std");
const Io = std.Io;
const o = @import("object.zig");
const Oid = o.Oid;
const refs = @import("refs.zig");
const Repo = @import("repo.zig").Repo;
const tr = @import("transport.zig");
const fmt = tr.fmt;
const eq = tr.eq;
const starts = tr.starts;
const Source = @import("pack_stream.zig").Source;
const log = @import("log.zig");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const Args = []const [:0]const u8;
const Ids = std.ArrayList(Oid);
const Ref = struct { name: Str, id: Oid };
const Refs = std.ArrayList(Ref);

fn fail(c: *Ctx, comptime pattern: Str, args: anytype) error{Rejected} {
    c.err.print("error: " ++ pattern ++ "\n", args) catch {};
    return error.Rejected;
}

pub const Bundle = struct {
    reader: *Io.File.Reader,
    algo: o.Algo = .sha1,
    heads: Refs = .empty,
    requires: Ids = .empty,

    pub fn open(c: *Ctx, path: Str) !Bundle {
        const stdin = eq(path, "-");
        const file = if (stdin) Io.File.stdin() else Io.Dir.cwd().openFile(c.io, path, .{}) catch return fail(c, "could not open '{s}'", .{path});
        errdefer if (!stdin) file.close(c.io);
        const reader = try c.gpa.create(Io.File.Reader);
        reader.* = file.readerStreaming(c.io, try c.gpa.alloc(u8, 65536));
        var b = Bundle{ .reader = reader };
        const r = &reader.interface;
        const sig = (try r.takeDelimiter('\n')) orelse "";
        const v3 = eq(sig, "# v3 git bundle");
        if (!v3 and !eq(sig, "# v2 git bundle")) return fail(c, "'{s}' does not look like a v2 or v3 bundle file", .{path});
        var capabilities = v3;
        while (try r.takeDelimiter('\n')) |line| {
            if (line.len == 0) return b;
            if (capabilities and line[0] == '@') {
                if (starts(line, "@object-format=")) {
                    b.algo = std.meta.stringToEnum(o.Algo, line[15..]) orelse return error.UnknownHash;
                    continue;
                }
                return fail(c, "unknown capability '{s}'", .{line[1..]});
            }
            capabilities = false;
            const negative = line[0] == '-';
            const value = if (negative) line[1..] else line;
            const hash = std.mem.sliceTo(value, ' ');
            const id = Oid.parseHex(b.algo, hash) catch return fail(c, "unrecognized header: {s}", .{line});
            if (negative) try b.requires.append(c.gpa, id) else {
                if (hash.len == value.len) return error.MissingRef;
                const name = value[hash.len + 1 ..];
                if (!eq(name, "HEAD") and (!starts(name, "refs/") or !refs.valid(name, false, false))) return error.InvalidRef;
                try b.heads.append(c.gpa, .{ .name = try c.gpa.dupe(u8, name), .id = id });
            }
        }
        return error.TruncatedBundle;
    }

    pub fn close(b: Bundle, c: *Ctx) void {
        b.reader.file.close(c.io);
    }

    fn check(b: Bundle, c: *Ctx, r: *const Repo) !void {
        if (r.algo != b.algo) return error.ObjectFormatMismatch;
        var missing = false;
        for (b.requires.items) |id| {
            if (r.hasObject(&id)) continue;
            if (!missing) try c.err.writeAll("error: Repository lacks these prerequisite commits:\n");
            missing = true;
            try c.err.print("error: {x} \n", .{id.bytes()});
        }
        if (missing) return error.Rejected;
        var graph = tr.Graph{ .repo = r };
        graph.walk(b.requires.items, true, null) catch return fail(c, "some prerequisite commits exist in the object store, but are not connected to the repository's history", .{});
    }

    pub fn download(b: Bundle, c: *Ctx, r: *const Repo) !Source {
        try b.check(c, r);
        const src = try Source.spool(c.io, r.commonDir(), b.algo);
        errdefer src.close();
        try src.receive(&b.reader.interface);
        if (b.requires.items.len > 0) try complete(c, r, src);
        try r.commonDir().createDirPath(c.io, "objects/pack");
        return src;
    }

    fn list(b: Bundle, c: *Ctx, patterns: Args) !void {
        for (b.heads.items) |ref| {
            if (patterns.len != 0) {
                for (patterns) |pat| {
                    if (eq(ref.name, pat)) break;
                } else continue;
            }
            try c.out.print("{x} {s}\n", .{ ref.id.bytes(), ref.name });
        }
    }

    fn verify(b: Bundle, c: *Ctx, path: Str, quiet: bool) !void {
        if (!quiet) {
            const w = c.out;
            const n = b.heads.items.len;
            if (n == 1) try w.writeAll("The bundle contains this ref:\n") else try w.print("The bundle contains these {d} refs:\n", .{n});
            try b.list(c, &.{});
            switch (b.requires.items.len) {
                0 => try w.writeAll("The bundle records a complete history.\n"),
                1 => try w.writeAll("The bundle requires this ref:\n"),
                else => |count| try w.print("The bundle requires these {d} refs:\n", .{count}),
            }
            for (b.requires.items) |id| try w.print("{x} \n", .{id.bytes()});
            try w.print("The bundle uses this hash algorithm: {t}\n", .{b.algo});
        }
        try c.err.print("{s} is okay\n", .{if (eq(path, "-")) @as(Str, "<stdin>") else path});
    }
};

pub fn run(c: *Ctx, args: Args) !void {
    if (args.len < 2) return error.Usage;
    const cmd = args[0];
    var i: usize = 1;
    var quiet = false;
    var version: ?u8 = null;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--quiet") or eq(arg, "-q")) quiet = true else if (starts(arg, "--version=")) version = try std.fmt.parseInt(u8, arg[10..], 10) else if (eq(arg, "--")) {
            i += 1;
            break;
        } else if (eq(arg, "--no-quiet") or eq(arg, "--progress")) quiet = false else break;
    }
    if (i >= args.len) return error.Usage;
    const path = args[i];
    const rest = args[i + 1 ..];
    if (eq(cmd, "create")) return create(c, path, version, rest);
    if (!eq(cmd, "list-heads") and !eq(cmd, "verify") and !eq(cmd, "unbundle")) return error.Usage;
    const b = try Bundle.open(c, path);
    defer if (!eq(path, "-")) b.close(c);
    if (eq(cmd, "list-heads")) return b.list(c, rest);
    var problem: @import("repo.zig").OpenFailure = .{};
    var r = @import("repo.zig").open(c.io, c.gpa, c.env, &problem) catch c.die("need a repository to {s} a bundle.", .{cmd});
    if (eq(cmd, "verify")) {
        try b.check(c, &r);
        return b.verify(c, path, quiet);
    }
    const src = try b.download(c, &r);
    defer src.close();
    var ids: Ids = .empty;
    for (b.heads.items) |ref| try ids.append(c.gpa, ref.id);
    try tr.install(c, &r, src, &.{}, ids.items, false, "bundle", null);
    try b.list(c, rest);
}

const History = @import("history.zig").Set;
fn revision(c: *Ctx, set: *History, arg: Str, ignore: bool) !void {
    set.parse(arg) catch |err| {
        if (ignore and err == error.NotFound) return;
        c.die("ambiguous argument '{s}': unknown revision or path not in the working tree.\nUse '--' to separate paths from revisions, like this:\n'git <command> [<revision>...] -- [<file>...]'", .{arg});
    };
    if (eq(arg, "--all") and set.store.lookup("HEAD") != null) try set.parse("HEAD");
}

fn create(c: *Ctx, path: Str, version: ?u8, args: Args) !void {
    var r = c.openRepo();
    const v = version orelse @as(u8, if (r.algo == .sha1) 2 else 3);
    if (v != 2 and v != 3) c.die("unsupported bundle version {d}", .{v});
    if (v == 2 and r.algo != .sha1) return error.RequiresVersionThree;
    var store = refs.Store{ .repo = &r };
    var set = History{ .store = &store, .err = c.err };
    var ignore = false;
    var limit: usize = std.math.maxInt(usize);
    var filter = @import("history_filter.zig").Filter{ .boundary = true };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--ignore-missing")) ignore = true else if (eq(arg, "--objects") or eq(arg, "--quiet") or eq(arg, "-q")) continue else if (eq(arg, "--stdin")) {
            var lines = std.mem.tokenizeScalar(u8, c.readStdin(), '\n');
            while (lines.next()) |line| try revision(c, &set, line, ignore);
        } else if (eq(arg, "--max-count") or eq(arg, "-n") or eq(arg, "--since")) {
            i += 1;
            if (i == args.len) return error.Usage;
            if (eq(arg, "--since")) {
                filter.since = try date(c, args[i]);
            } else limit = try std.fmt.parseInt(usize, args[i], 10);
        } else if (starts(arg, "--max-count=")) {
            limit = try std.fmt.parseInt(usize, arg[12..], 10);
        } else if (arg.len > 1 and arg[0] == '-' and std.ascii.isDigit(arg[1])) {
            limit = try std.fmt.parseInt(usize, arg[1..], 10);
        } else if (starts(arg, "--since=")) {
            filter.since = try date(c, arg[8..]);
        } else try revision(c, &set, arg, ignore);
    }
    var walk = log.Walker{ .repo = &r };
    var exclude: Ids = .empty;
    for (set.tips.items) |tip| {
        if (tip.negative) try exclude.append(c.gpa, tip.id);
        const id = refs.peel(&r, tip.id, .commit) catch |err| switch (err) {
            error.WrongType => continue,
            else => return err,
        };
        if (tip.negative) try walk.exclude(id) else try walk.include(id);
    }
    var selected: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    var header: Io.Writer.Allocating = .init(c.gpa);
    const w = &header.writer;
    try w.print("# v{d} git bundle\n", .{v});
    if (v == 3) try w.print("@object-format={t}\n", .{r.algo});
    const records = try walk.walk(.{ .limit = limit, .filter = &filter });
    // Emit the boundary parents before the named tips.
    var reverse = std.mem.reverseIterator(records);
    while (reverse.next()) |rec| {
        if (!rec.boundary) {
            try selected.put(c.gpa, rec.oid, {});
            continue;
        }
        try w.print("-{x} {s}\n", .{ rec.oid.bytes(), (try log.Message.parse(c.gpa, rec.message)).subject });
        try exclude.append(c.gpa, rec.oid);
    }
    var wants: Ids = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (set.tips.items) |tip| {
        if (tip.negative) continue;
        const ref = store.lookup(tip.name) orelse continue;
        const name = if (eq(tip.name, "HEAD")) tip.name else ref.name;
        if (!ref.oid.eql(tip.id) or (try seen.getOrPut(c.gpa, name)).found_existing) continue;
        const kind = (try r.readHeader(&tip.id)).kind;
        if (kind == .commit and !selected.contains(tip.id)) continue;
        if (kind == .tag and filter.since > 0) {
            const tag = try r.readObject(&tip.id);
            var lines = std.mem.tokenizeScalar(u8, tag.data, '\n');
            const when = while (lines.next()) |line| {
                if (starts(line, "tagger ")) break (try log.identity(line[7..])).date;
            } else continue;
            if (try date(c, when) < filter.since) continue;
        }
        try w.print("{x} {s}\n", .{ tip.id.bytes(), name });
        try wants.append(c.gpa, tip.id);
    }
    if (wants.items.len == 0) c.die("Refusing to create empty bundle.", .{});
    try w.writeByte('\n');
    if (eq(path, "-")) {
        try c.out.writeAll(header.written());
        try tr.encode(&r, wants.items, exclude.items, true, c.out);
        return c.out.flush();
    }
    var lock = try @import("index.zig").Lock.acquire(c.io, fmt(c, "{s}.lock", .{path}), path);
    defer lock.deinit(c.io);
    var buf: [65536]u8 = undefined;
    var output = lock.file.writerStreaming(c.io, &buf);
    try output.interface.writeAll(header.written());
    try tr.encode(&r, wants.items, exclude.items, true, &output.interface);
    try output.interface.flush();
    try lock.commit(c.io, "");
}

// Git can send REF deltas against prerequisite objects. First verify the
// entire original pack, then append plain local bases to the anonymous spool.
// The receiving transport scans the resulting complete pack again.
fn complete(c: *Ctx, r: *const Repo, src: Source) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var missing: Ids = .empty;
    if (src.scanBases(a, r.pack_cache.bases.limit, &missing)) |_| return else |err| if (err != error.MissingBase) return err;
    var bases: Ids = .empty;
    var seen: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    for (missing.items) |id| if (!(try seen.getOrPut(a, id)).found_existing and r.hasObject(&id)) {
        try bases.append(a, id);
    };
    if (bases.items.len == 0) return error.MissingBase;
    const append = try Source.spool(c.io, r.commonDir(), r.algo);
    defer append.close();
    var buf: [65536]u8 = undefined;
    var w = append.file.writer(c.io, &buf);
    try @import("pack_write.zig").sendIds(r, bases.items, .{ .window = 0 }, &w.interface);
    try w.interface.flush();
    var count: [4]u8 = undefined;
    if (try src.file.readPositionalAll(c.io, &count, 8) != 4) return error.TruncatedPack;
    const new = try std.math.add(u32, std.mem.readInt(u32, &count, .big), @intCast(bases.items.len));
    std.mem.writeInt(u32, &count, new, .big);
    try src.file.writePositionalAll(c.io, &count, 8);
    var hash = @import("pack_stream.zig").Hash.init(r.algo);
    var pos: usize = 0;
    for ([_]Source{ src, append }, 0..) |part, i| {
        const end = (try part.length()) - r.algo.len();
        var off: usize = if (i == 0) 0 else 12;
        while (off < end) {
            const block = buf[0..@min(buf.len, end - off)];
            if (try part.file.readPositionalAll(c.io, block, off) != block.len) return error.TruncatedPack;
            hash.update(block);
            if (i != 0) try src.file.writePositionalAll(c.io, block, pos);
            off += block.len;
            pos += block.len;
        }
    }
    try src.file.writePositionalAll(c.io, hash.finish().bytes(), pos);
}

pub fn date(c: *Ctx, raw: Str) !u64 {
    const text = std.mem.trimStart(u8, raw, "@");
    const seconds = std.mem.sliceTo(text, ' ');
    if (seconds.len == text.len or (text.len == seconds.len + 6 and std.mem.indexOfScalar(u8, "+-", text[seconds.len + 1]) != null)) {
        if (std.fmt.parseInt(u64, seconds, 10)) |n| return n else |_| {}
    }
    const calendar = @import("refs_date.zig");
    if (calendar.parse(text)) |t| return t else |_| {}
    var parts = std.mem.tokenizeAny(u8, text, ". ,");
    var fields: [6]Str = undefined;
    var n: usize = 0;
    while (parts.next()) |field| {
        if (n == fields.len) return error.BadDate;
        fields[n] = field;
        n += 1;
    }
    if (n < 5) return error.BadDate;
    const f = fields[n - 5 ..];
    const first = std.ascii.isDigit(f[0][0]);
    const clock = std.mem.indexOfScalar(u8, f[2], ':') != null;
    const local = try calendar.parse(fmt(c, "{s} {s} {s} {s}", .{ f[@intFromBool(first)], f[@intFromBool(!first)], f[if (clock) 3 else 2], f[if (clock) 2 else 3] }));
    return std.math.cast(u64, @as(i64, @intCast(local)) - try @import("log_date.zig").offset(f[4])) orelse error.BadDate;
}
