const std = @import("std");
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const refs = @import("refs.zig");
const object = @import("object.zig");
const Oid = object.Oid;
const p = @import("plumbing.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const Mode = enum { batch, check, command };
const Request = struct { name: Str, contents: bool };
const Options = struct {
    mode: ?Mode = null,
    format: Str = "%(objectname) %(objecttype) %(objectsize)",
    rest: bool = false,
    follow: bool = false,
    all: bool = false,
    unordered: bool = false,
    buffer: bool = false,
    input: u8 = '\n',
    output: u8 = '\n',
};
pub fn handles(args: Args) bool {
    for (args) |arg| if (starts(arg, "--batch") or eq(arg, "--follow-symlinks") or eq(arg, "--buffer") or eq(arg, "--unordered") or eq(arg, "-z") or eq(arg, "-Z")) return true;
    return false;
}

fn usage(ctx: *Ctx, comptime fmt: Str, values: anytype) noreturn {
    ctx.err.print(fmt ++ "\n", values) catch {};
    ctx.usage("git cat-file (--batch | --batch-check | --batch-command) [<options>]");
}

fn parse(ctx: *Ctx, args: Args) Options {
    var o = Options{};
    var other: ?Str = null;
    var extra = false;
    for (args) |arg| {
        const key = mem.sliceTo(arg, '=');
        if (eq(key, "--batch") or eq(key, "--batch-check") or eq(key, "--batch-command")) {
            if (o.mode != null) {
                ctx.err.writeAll("error: only one batch option may be specified\n") catch {};
                ctx.exit(129);
            }
            o.mode = if (eq(key, "--batch")) .batch else if (eq(key, "--batch-check")) .check else .command;
            if (key.len < arg.len) o.format = arg[key.len + 1 ..];
            {}
        } else if (eq(arg, "--batch-all-objects")) {
            o.all = true;
        } else if (eq(arg, "--unordered")) {
            o.unordered = true;
        } else if (eq(arg, "--buffer")) {
            o.buffer = true;
        } else if (eq(arg, "--no-buffer")) {
            o.buffer = false;
        } else if (eq(arg, "--follow-symlinks")) {
            o.follow = true;
        } else if (eq(arg, "-z")) {
            o.input = 0;
        } else if (eq(arg, "-Z")) {
            o.input = 0;
            o.output = 0;
            {}
        } else if (eq(key, "--path")) {
            usage(ctx, "fatal: '--path=<path|tree-ish>' needs '--filters' or '--textconv'", .{});
        } else if (eq(arg, "--allow-unknown-type")) {
            ctx.die("invalid object type", .{});
        } else if (starts(arg, "-")) {
            other = arg;
        } else {
            extra = true;
        }
    }
    if (other) |v| {
        if (o.all) usage(ctx, "error: {s} is incompatible with --batch-all-objects", .{v});
        if (o.mode != null) usage(ctx, "fatal: '{s}' is incompatible with batch mode", .{v});
    }
    if (o.mode == null) usage(ctx, "fatal: '{s}' requires a batch mode", .{if (o.all) "--batch-all-objects" else if (o.follow) "--follow-symlinks" else if (o.buffer) "--buffer" else args[0]});
    if (extra) usage(ctx, "fatal: batch modes take no arguments", .{});
    var f = p.Format{ .rest = o.format, .mode = .batch };
    while (f.next(ctx)) |t| if (t == .atom) {
        const a = t.atom;
        if (eq(a, "rest")) o.rest = true else if (!eq(a, "objectname") and !eq(a, "objecttype") and !eq(a, "objectsize") and !eq(a, "objectsize:disk") and !eq(a, "deltabase")) ctx.die("unknown format element: {s}", .{a});
    };
    return o;
}

const Batch = struct {
    ctx: *Ctx,
    r: *Repo,
    o: Options,
    alternates: []const *Repo = &.{},

    fn status(b: Batch, label: Str, text: Str) !?Oid {
        const sep = b.o.output;
        try b.ctx.out.print("{s} {d}{c}{s}{c}", .{ label, text.len, sep, text, sep });
        return null;
    }

    // Resolve links in the tree only. Once a traversal escapes the root,
    // report the remaining target verbatim without accessing the host.
    fn follow(b: Batch, name: Str, colon: usize) !?Oid {
        const r = b.r;
        var dirs: std.ArrayList(Oid) = .empty;
        try dirs.append(r.gpa, try refs.peel(r, try refs.resolve(r, name[0..colon], b.ctx.err), .tree));
        var path = name[colon + 1 ..];
        var links: usize = 0;
        while (path.len != 0) {
            const part = mem.sliceTo(path, '/');
            const more = part.len < path.len;
            const suffix = path[part.len..];
            path = if (more) suffix[1..] else "";
            if (part.len == 0 or eq(part, ".")) continue;
            if (eq(part, "..")) {
                if (dirs.items.len == 1) return b.status("symlink", try mem.concat(r.gpa, u8, &.{ part, suffix }));
                _ = dirs.pop();
                continue;
            }
            const dir = try r.readObject(&dirs.items[dirs.items.len - 1]);
            var it = @import("tree.zig").iterate(r.algo, dir.data);
            while (try it.next()) |e| {
                if (!eq(e.name, part)) continue;
                if (e.mode == 0o120000) {
                    links += 1;
                    if (links > 40) return b.status("loop", name);
                    const target = (try r.readObject(&e.oid)).data;
                    path = try mem.concat(r.gpa, u8, &.{ target, suffix });
                    if (starts(path, "/")) return b.status("symlink", path);
                } else if (!more) return e.oid else if (!e.isTree()) return b.status("notdir", name) else try dirs.append(r.gpa, e.oid);
                break;
            } else {
                if (links > 0) return b.status("dangling", name);
                return error.NotFound;
            }
        }
        return dirs.items[dirs.items.len - 1];
    }

    fn resolve(b: Batch, input: Str) !?Oid {
        var name = input;
        if (mem.indexOfScalar(u8, input, ':')) |colon| {
            const path = input[colon + 1 ..];
            if (starts(path, "./") or starts(path, "../")) {
                const a = b.ctx.gpa;
                var state = try @import("cmd_index.zig").initState(b.ctx, b.r, try std.process.currentPathAlloc(b.ctx.io, a));
                const relative = state.normalize(path) catch b.ctx.exit(128);
                name = try mem.concat(a, u8, &.{ input[0 .. colon + 1], relative });
            }
        }
        if (b.o.follow) if (mem.indexOfScalar(u8, name, ':')) |i| {
            if (i > 0) return b.follow(name, i);
        };
        var other: ?u2 = null;
        return try @import("cmd_refs.zig").indexRevision(b.ctx, b.r, name, &other) orelse try refs.resolve(b.r, name, b.ctx.err);
    }

    fn ambiguous(b: Batch, name: Str) !void {
        try b.ctx.err.print("error: short object ID {s} is ambiguous\nhint: The candidates are:\n", .{name});
        for (try p.inventory(b.ctx, b.r)) |id| {
            var buf: [64]u8 = undefined;
            if (!std.ascii.startsWithIgnoreCase(id.hex(&buf), name)) continue;
            const h = try b.r.readHeader(&id);
            try b.ctx.err.print("hint:   {s} {t}\n", .{ refs.abbrev(b.r, id, 7, &buf), h.kind });
        }
        try b.ctx.out.print("{s} ambiguous{c}", .{ name, b.o.output });
    }

    fn process(b: Batch, req: Request, known: ?Oid) !void {
        const ctx = b.ctx;
        const w = ctx.out;
        const r = b.r;
        const sep = b.o.output;
        const n = if (b.o.rest) mem.indexOfAny(u8, req.name, " \t") orelse req.name.len else req.name.len;
        const name = req.name[0..n];
        const rest = mem.trimStart(u8, req.name[n..], " \t");
        const id = known orelse (b.resolve(name) catch |err| {
            if (err == error.Ambiguous) return b.ambiguous(name);
            if (err == error.WriteFailed or err == error.OutOfMemory) return err;
            return w.print("{s} missing{c}", .{ name, sep });
        } orelse return);
        var buf: [64]u8 = undefined;
        var actual = id;
        if (!b.o.all and ctx.env.get("GIT_NO_REPLACE_OBJECTS") == null) {
            var store = refs.Store{ .repo = r };
            for (0..5) |_| {
                const v = try store.raw(store.fmt("refs/replace/{s}", .{actual.hex(&buf)}));
                actual = v.oid orelse break;
            } else ctx.die("replace depth too high for object {s}", .{id.hex(&buf)});
        }
        if (b.alternates.len != 0 and !r.hasObject(&actual)) {
            for (b.alternates) |alt| if (alt.hasObject(&actual)) {
                r.dir = alt.dir;
                r.common = null;
                break;
            };
        }
        const h = r.readHeader(&actual) catch |e| switch (e) {
            error.UnknownType => ctx.die("invalid object type", .{}),
            else => return w.print("{s} missing{c}", .{ name, sep }),
        };
        var f = p.Format{ .rest = b.o.format, .mode = .batch };
        while (f.next(ctx)) |t| switch (t) {
            .literal => |v| try w.writeAll(v),
            .byte => |v| try w.writeByte(v),
            .atom => |a| {
                if (eq(a, "objectname")) {
                    try w.writeAll(id.hex(&buf));
                } else if (eq(a, "objecttype")) {
                    try w.writeAll(@tagName(h.kind));
                } else if (eq(a, "objectsize")) {
                    try w.print("{d}", .{h.size});
                } else if (eq(a, "rest")) {
                    try w.writeAll(rest);
                } else if (eq(a, "deltabase")) {
                    try w.writeAll((try p.storage(r, actual)).base.hex(&buf));
                } else {
                    try w.print("{d}", .{(try p.storage(r, actual)).disk});
                }
            },
        };
        try w.writeByte(sep);
        if (req.contents) {
            const obj = r.readObject(&actual) catch ctx.die("could not read {s}", .{id.hex(&buf)});
            try w.writeAll(obj.data);
            try w.writeByte(sep);
        }
    }

    fn one(b: Batch, req: Request, known: ?Oid) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var ctx = b.ctx.*;
        var r = b.r.*;
        ctx.gpa = arena.allocator();
        r.gpa = ctx.gpa;
        const local = Batch{ .ctx = &ctx, .r = &r, .o = b.o, .alternates = b.alternates };
        try local.process(req, known);
        if (!b.o.buffer and !b.o.all) try ctx.out.flush();
    }

    fn openAlternates(b: Batch) ![]*Repo {
        const a = b.ctx.gpa;
        // A local shared clone normally points at another Git objects directory.
        const alt = b.r.commonDir().readFileAlloc(b.ctx.io, "objects/info/alternates", a, .limited(1 << 20)) catch "";
        var paths = mem.tokenizeScalar(u8, alt, '\n');
        var opened: std.ArrayList(*Repo) = .empty;
        while (paths.next()) |path| {
            if (!eq(std.fs.path.basename(path), "objects")) continue;
            const r = try a.create(Repo);
            r.* = b.r.*;
            r.common = null;
            const base = std.fs.path.dirname(path) orelse ".";
            const dir = try std.fs.path.resolve(a, &.{ b.r.path, "objects", base });
            r.dir = std.Io.Dir.cwd().openDir(r.io, dir, .{}) catch continue;
            try opened.append(a, r);
        }
        return opened.items;
    }

    fn enumerate(b: Batch) !void {
        const a = b.ctx.gpa;
        var ids: std.AutoArrayHashMapUnmanaged(Oid, *Repo) = .empty;
        for (try p.inventory(b.ctx, b.r)) |id| try ids.put(a, id, b.r);
        for (b.alternates) |r| {
            for (try p.inventory(b.ctx, r)) |id| _ = try ids.getOrPutValue(a, id, r);
        }
        const keys = try a.dupe(Oid, ids.keys());
        if (!b.o.unordered) mem.sort(Oid, keys, {}, p.lessId);
        for (keys) |id| {
            var local = b;
            local.r = ids.get(id).?;
            try local.one(.{ .name = "", .contents = b.o.mode == .batch }, id);
        }
    }
};

fn command(ctx: *Ctx, line: Str, buffer: bool) ?Request {
    if (line.len == 0) ctx.die("empty command in input", .{});
    if (std.ascii.isWhitespace(line[0])) ctx.die("whitespace before command: '{s}'", .{line});
    const cmd = mem.sliceTo(line, ' ');
    if (eq(cmd, "flush")) {
        if (cmd.len != line.len) ctx.die("flush takes no arguments", .{});
        if (!buffer) ctx.die("flush is only for --buffer mode", .{});
        return null;
    }
    if (!eq(cmd, "info") and !eq(cmd, "contents")) ctx.die("unknown command: '{s}'", .{line});
    if (cmd.len == line.len) ctx.die("{s} requires arguments", .{cmd});
    return .{ .name = line[cmd.len + 1 ..], .contents = eq(cmd, "contents") };
}

pub fn run(ctx: *Ctx, args: Args) !void {
    const o = parse(ctx, args);
    var r = ctx.openRepo();
    defer r.deinit();
    var b = Batch{ .ctx = ctx, .r = &r, .o = o };
    b.alternates = try b.openAlternates();
    defer for (b.alternates) |alt| alt.dir.close(ctx.io);
    if (o.all) return b.enumerate();
    var buf: [8192]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(ctx.io, &buf);
    const in = &input.interface;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var pending: std.ArrayList(Request) = .empty;
    while (true) {
        var line = std.Io.Writer.Allocating.init(arena.allocator());
        const n = try in.streamDelimiterEnding(&line.writer, o.input);
        const eof = in.seek == in.end;
        if (!eof) in.toss(1);
        if (eof and n == 0) {
            if (!eq(ctx.env.get("GIT_TEST_CAT_FILE_NO_FLUSH_ON_EXIT") orelse "", "1")) for (pending.items) |req| try b.one(req, null);
            break;
        }
        const text = line.written();
        if (o.mode == .command) {
            if (command(ctx, text, o.buffer)) |req| {
                if (o.buffer) {
                    try pending.append(arena.allocator(), req);
                    continue;
                }
                try b.one(req, null);
            } else {
                for (pending.items) |req| try b.one(req, null);
                try ctx.out.flush();
                pending = .empty;
            }
        } else try b.one(.{ .name = text, .contents = o.mode == .batch }, null);
        _ = arena.reset(.retain_capacity);
    }
}
