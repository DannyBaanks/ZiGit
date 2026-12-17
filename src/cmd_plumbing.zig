const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const refs = @import("refs.zig");
const idx = @import("cmd_index.zig");
const tree = @import("tree.zig");
const p = @import("plumbing.zig");
const Oid = @import("object.zig").Oid;
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const mem = std.mem;

const usage = "git ls-tree [<options>] <tree-ish> [<path>...]";
const normal = "%(objectmode) %(objecttype) %(objectname)%x09%(path)";
const long = "%(objectmode) %(objecttype) %(objectname) %(objectsize:padded)%x09%(path)";

const Listing = struct {
    state: *idx.State,
    recursive: bool = false,
    trees: bool = false,
    dirs: bool = false,
    nul: bool = false,
    full: bool = false,
    abbrev: usize = 64,
    format: ?Str = null,
    specs: std.ArrayList(Str) = .empty,

    fn select(l: *Listing, fmt: Str) void {
        if (l.format != null) l.state.ctx.usage(usage);
        l.format = fmt;
    }

    fn write(l: *Listing, e: tree.Entry, path: Str) !void {
        const s = l.state;
        const w = s.ctx.out;
        var f = p.Format{ .rest = l.format orelse normal, .mode = .tree };
        var buf: [64]u8 = undefined;
        while (f.next(s.ctx)) |t| switch (t) {
            .literal => |v| try w.writeAll(v),
            .byte => |v| try w.writeByte(v),
            .atom => |a| {
                if (eq(a, "objectmode")) {
                    try w.print("{o:0>6}", .{e.mode});
                } else if (eq(a, "objecttype")) {
                    try w.writeAll(e.kindName());
                } else if (eq(a, "objectname")) {
                    try w.writeAll(refs.abbrev(s.repo, e.oid, l.abbrev, &buf));
                } else if (eq(a, "objectsize") or eq(a, "objectsize:padded")) {
                    const size: Str = if (!eq(e.kindName(), "blob")) "-" else if (s.repo.readHeader(&e.oid)) |h| try std.fmt.bufPrint(&buf, "{d}", .{h.size}) else |_| "BAD";
                    if (eq(a, "objectsize:padded")) try w.print("{s:>7}", .{size}) else try w.writeAll(size);
                } else if (eq(a, "path")) {
                    const relative = if (l.full or s.prefix.len == 0) path else if (starts(path, s.prefix)) path[s.prefix.len..] else try std.fs.path.relativePosix(s.ctx.gpa, s.root, s.prefix, path);
                    const name = if (relative.len == 0) "./" else relative;
                    if (l.nul) try w.writeAll(name) else try idx.quoted(w, name, idx.enabled(s.cfg.get("core", "quotepath"), true));
                } else s.ctx.die("bad ls-tree format: %({s})", .{a});
            },
        };
        try w.writeByte(if (l.nul) 0 else '\n');
    }

    fn walk(l: *Listing, id: Oid, prefix: Str, depth: usize) anyerror!void {
        const s = l.state;
        if (depth > 512) s.ctx.die("tree too deep", .{});
        const obj = try s.repo.readObject(&id);
        if (obj.kind != .tree) return error.NotTree;
        var it = tree.iterate(id.algo, obj.data);
        while (try it.next()) |e| {
            const path = try mem.concat(s.ctx.gpa, u8, &.{ prefix, e.name });
            var selected = l.specs.items.len == 0;
            var descend = false;
            for (l.specs.items) |spec| {
                if (spec.len == 0 or eq(spec, path) or (starts(path, spec) and (spec[spec.len - 1] == '/' or path[spec.len] == '/'))) selected = true;
                if (e.isTree() and spec.len > path.len and starts(spec, path) and spec[path.len] == '/') descend = true;
            }
            if (!selected and !descend) continue;
            if (e.isTree() and (l.recursive or descend)) {
                if (l.trees) try l.write(e, path);
                try l.walk(e.oid, try mem.concat(s.ctx.gpa, u8, &.{ path, "/" }), depth + 1);
            } else if (!l.dirs or e.isTree()) try l.write(e, path);
        }
    }
};

pub fn lsTree(ctx: *Ctx, args: Args) !void {
    var r = ctx.openRepo();
    defer r.deinit();
    var s = try idx.initState(ctx, &r, try std.process.currentPathAlloc(ctx.io, ctx.gpa));
    var l = Listing{ .state = &s };
    var name: ?Str = null;
    var paths = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (paths or !starts(arg, "-")) {
            if (name == null) {
                name = arg;
                continue;
            }
            var base = s;
            var path: Str = arg;
            if (starts(arg, ":/") or starts(arg, ":(top)")) {
                base.prefix = "";
                path = arg[if (starts(arg, ":/")) @as(usize, 2) else 6..];
            }
            const raw = if (eq(path, ".") or eq(path, "..") or mem.endsWith(u8, path, "/.") or mem.endsWith(u8, path, "/..")) try mem.concat(ctx.gpa, u8, &.{ path, "/" }) else path;
            try l.specs.append(ctx.gpa, base.normalize(raw) catch ctx.exit(128));
        } else if (eq(arg, "--")) paths = true else if (eq(arg, "--full-tree")) {
            s.prefix = "";
            l.full = true;
            {}
        } else if (eq(arg, "--full-name")) {
            l.full = true;
        } else if (eq(arg, "--no-full-name")) {
            l.full = false;
        } else if (eq(arg, "--name-only") or eq(arg, "--name-status")) {
            l.select("%(path)");
        } else if (eq(arg, "--object-only")) {
            l.select("%(objectname)");
        } else if (eq(arg, "--long")) {
            l.select(long);
        } else if (eq(arg, "--abbrev")) {
            l.abbrev = std.fmt.parseInt(usize, s.cfg.get("core", "abbrev") orelse "7", 10) catch 7;
        } else if (starts(arg, "--abbrev=")) {
            l.abbrev = std.fmt.parseInt(usize, arg[9..], 10) catch ctx.usage(usage);
        } else if (starts(arg, "--format=")) {
            l.select(arg[9..]);
        } else if (eq(arg, "--format") and i + 1 < args.len) {
            i += 1;
            l.select(args[i]);
        } else for (arg[1..]) |c| switch (c) {
            'r' => l.recursive = true,
            't' => l.trees = true,
            'd' => l.dirs = true,
            'z' => l.nul = true,
            'l' => l.select(long),
            else => ctx.usage(usage),
        };
    }
    if (l.abbrev == 0) l.abbrev = 64;
    if (l.dirs and l.recursive) l.trees = true;
    if (l.specs.items.len == 0 and s.prefix.len > 0) try l.specs.append(ctx.gpa, s.prefix);
    const rev = name orelse ctx.usage(usage);
    const id = refs.resolve(&r, rev, ctx.err) catch ctx.die("Not a valid object name {s}", .{rev});
    const root = refs.peel(&r, id, .tree) catch ctx.die("not a tree object", .{});
    l.walk(root, "", 0) catch ctx.die("unable to read tree", .{});
}
