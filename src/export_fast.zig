const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const o = @import("object.zig");
const Oid = o.Oid;
const refs = @import("refs.zig");
const Repo = @import("repo.zig").Repo;
const tr = @import("transport.zig");
const fmt = tr.fmt;
const eq = tr.eq;
const starts = tr.starts;
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const idx = @import("index.zig");
const tree = @import("tree.zig");
const ci = @import("cmd_index.zig");
const Args = []const [:0]const u8;

pub const State = struct {
    c: *Ctx,
    r: *Repo,
    objects: std.AutoArrayHashMapUnmanaged(Oid, o.Object) = .empty,
    marks: std.AutoHashMapUnmanaged(u64, Oid) = .empty,
    max: u64 = 0,
    output: ?Str = null,

    pub fn read(s: *State, id: Oid) !o.Object {
        return s.objects.get(id) orelse try s.r.readObject(&id);
    }
    pub fn put(s: *State, kind: o.Kind, data: []u8) !Oid {
        const id = o.hash(s.r.algo, kind, data);
        if (!s.objects.contains(id) and !s.r.hasObject(&id)) try s.objects.put(s.c.gpa, id, .{ .kind = kind, .data = data });
        return id;
    }
    pub fn mark(s: *State, n: u64, id: Oid) !void {
        if (n == 0) return error.BadMark;
        s.max = @max(n, s.max);
        try s.marks.put(s.c.gpa, n, id);
    }
    pub fn save(s: *State) !void {
        const file = s.output orelse return;
        const c = s.c;
        var ordered: std.ArrayList(u64) = .empty;
        var it = s.marks.keyIterator();
        while (it.next()) |n| try ordered.append(c.gpa, n.*);
        mem.sort(u64, ordered.items, {}, std.sort.asc(u64));
        var out: Io.Writer.Allocating = .init(c.gpa);
        for (ordered.items) |n| try out.writer.print(":{d} {x}\n", .{ n, s.marks.get(n).?.bytes() });
        if (std.fs.path.dirname(file)) |dir| try Io.Dir.cwd().createDirPath(c.io, dir);
        var lock = try idx.Lock.acquire(c.io, fmt(c, "{s}.lock", .{file}), file);
        defer lock.deinit(c.io);
        try lock.commit(c.io, out.written());
    }
    pub fn options(s: *State, arg: Str) !bool {
        const c = s.c;
        const key = mem.sliceTo(arg, '=');
        if (key.len == arg.len) return false;
        const file = arg[key.len + 1 ..];
        if (eq(key, "export-marks")) s.output = file else if (eq(key, "import-marks") or eq(key, "import-marks-if-exists")) {
            const data = Io.Dir.cwd().readFileAlloc(c.io, file, c.gpa, .unlimited) catch |err| {
                if (err == error.FileNotFound and eq(key, "import-marks-if-exists")) return true;
                return err;
            };
            var lines = mem.tokenizeScalar(u8, data, '\n');
            while (lines.next()) |line| {
                const num = mem.sliceTo(line, ' ');
                if (num.len == line.len or num.len < 2 or num[0] != ':') return error.BadMark;
                const id = try Oid.parseHex(s.r.algo, line[num.len + 1 ..]);
                if (!s.r.hasObject(&id)) return error.MissingObject;
                try s.mark(try std.fmt.parseInt(u64, num[1..], 10), id);
            }
        } else return false;
        return true;
    }

    pub fn flatten(s: *State, list: *idx.Index, id: Oid, prefix: Str, depth: usize) anyerror!void {
        if (depth > 256) return error.TooDeep;
        if (id.eql(o.hash(id.algo, .tree, ""))) return;
        const obj = try s.read(id);
        if (obj.kind != .tree) return error.NotTree;
        var it = tree.iterate(id.algo, obj.data);
        while (try it.next()) |e| {
            const path = fmt(s.c, "{s}{s}", .{ prefix, e.name });
            if (e.isTree()) try s.flatten(list, e.oid, fmt(s.c, "{s}/", .{path}), depth + 1) else try list.put(s.c.gpa, .{ .path = path, .oid = e.oid, .stat = .{ .mode = e.mode } });
        }
    }

    pub fn build(s: *State, items: []const idx.Entry, depth: usize) anyerror!Oid {
        var entries: std.ArrayList(tree.Entry) = .empty;
        var i: usize = 0;
        while (i < items.len) {
            const e = items[i];
            const name = mem.sliceTo(e.path[depth..], '/');
            const end = depth + name.len;
            if (end == e.path.len) {
                try entries.append(s.c.gpa, .{ .name = name, .mode = e.stat.mode, .oid = e.oid });
                i += 1;
            } else {
                const start = i;
                while (i < items.len and starts(items[i].path, e.path[0 .. end + 1])) i += 1;
                try entries.append(s.c.gpa, .{ .name = name, .mode = 0o40000, .oid = try s.build(items[start..i], end + 1) });
            }
        }
        return s.put(.tree, try tree.build(s.c.gpa, entries.items));
    }
};

pub fn run(c: *Ctx, args: Args, importing: bool) !void {
    var r = c.openRepo();
    var state = State{ .c = c, .r = &r };
    if (importing) return @import("export_import.zig").run(&state, args);
    return @import("export_stream.zig").run(&state, args);
}
