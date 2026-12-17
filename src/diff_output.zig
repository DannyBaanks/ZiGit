//! Format a queue of changes. A working file has a computed blob id for
//! patches but an unknown id in raw records.
const std = @import("std");
const sm = @import("sub_diff.zig");
const obj = @import("object.zig");
const refs = @import("refs.zig");
const diff = @import("diff.zig");
const quoted = @import("cmd_index.zig").quoted;
const Repo = @import("repo.zig").Repo;
const Bytes = []const u8;
const Writer = std.Io.Writer;
const stat_mod = @import("diff_stat.zig");

pub const File = struct {
    path: Bytes,
    mode: u32,
    oid: obj.Oid,
    data: ?Bytes = null,
    working: bool = false,
    stdin: bool = false,
    sub: sm.Dirty = .{},

    pub fn missing(path: Bytes, algo: obj.Algo) File {
        return .{ .path = path, .mode = 0, .oid = .{ .algo = algo }, .data = "" };
    }

    pub fn disk(path: Bytes, mode: u32, algo: obj.Algo, data: Bytes) File {
        return .{ .path = path, .mode = mode, .oid = obj.hash(algo, .blob, data), .data = data, .working = true };
    }

    pub fn load(f: *File, r: ?*const Repo) !Bytes {
        if (f.data) |data| return data;
        if (f.mode == 0o160000) {
            var buf: [64]u8 = undefined;
            f.data = try std.fmt.allocPrint(r.?.gpa, "Subproject commit {s}{s}\n", .{ f.oid.hex(&buf), if (f.sub.dirty()) @as(Bytes, "-dirty") else "" });
        } else {
            const blob = try r.?.readObject(&f.oid);
            if (blob.kind != .blob) return error.ExpectedBlob;
            f.data = blob.data;
        }
        return f.data.?;
    }
};

pub const Change = struct {
    old: File,
    new: File,
    move: enum { none, rename, copy } = .none,
    score: usize = 0,
    suppressed: bool = false,
    binary: ?bool = null,

    pub fn isBinary(c: Change, x: Bytes, y: Bytes) bool {
        return c.binary orelse (diff.binary(x) or diff.binary(y));
    }

    pub fn status(c: Change) u8 {
        if (c.move != .none) return if (c.move == .rename) 'R' else 'C';
        if (c.old.mode == 0) return 'A';
        if (c.new.mode == 0) return 'D';
        if (c.old.mode >> 12 != c.new.mode >> 12) return 'T';
        return 'M';
    }
    pub fn path(c: Change) Bytes {
        return if (c.old.mode == 0) c.new.path else c.old.path;
    }
    pub fn same(c: Change) bool {
        return !c.new.sub.dirty() and !c.old.sub.dirty() and c.move == .none and c.old.mode == c.new.mode and c.old.oid.eql(c.new.oid);
    }
};

pub const Formats = struct {
    raw: bool = false,
    patch: bool = false,
    names: bool = false,
    status: bool = false,
    stat: bool = false,
    num: bool = false,
    short: bool = false,
    summary: bool = false,
    pub fn stats(f: Formats) bool {
        return f.stat or f.num or f.short;
    }
};

pub const Output = struct {
    a: std.mem.Allocator,
    w: *Writer,
    repo: ?*const Repo = null,
    lines: diff.Options = .{},
    fmt: Formats = .{},
    stat: stat_mod.Options = .{},
    src: Bytes = "a/",
    dst: Bytes = "b/",
    zero: bool = false,
    high: bool = true,
    text: bool = false,
    full: bool = false,
    abbrev: usize = 7,
    raw_len: usize = 7,
    ellipsis: bool = false,
    sub_format: sm.Format = .short,
    sub_state: ?*@import("cmd_index.zig").State = null,

    pub fn term(o: Output) u8 {
        return if (o.zero) 0 else '\n';
    }

    fn name(o: Output, path: Bytes) !void {
        if (o.zero) try o.w.writeAll(path) else try quoted(o.w, path, o.high);
    }
    fn hex(o: Output, f: File, raw: bool, buf: *[64]u8) Bytes {
        const id = if (f.stdin or (raw and f.working)) obj.Oid{ .algo = f.oid.algo } else f.oid;
        const count = if (raw) o.raw_len else if (o.full) 64 else o.abbrev;
        const part = if (o.repo) |repo| refs.abbrev(repo, id, count, buf) else id.hex(buf)[0..@min(id.algo.hexLen(), count)];
        if (raw and o.ellipsis) {
            if (part.len + 3 >= id.algo.hexLen()) return id.hex(buf);
            @memcpy(buf[part.len..][0..3], "...");
            return buf[0 .. part.len + 3];
        }
        return part;
    }
    fn record(o: Output, c: Change) !void {
        const w = o.w;
        if (o.fmt.names) {
            try o.name(c.new.path);
        } else {
            if (!o.fmt.status) {
                var l: [64]u8 = undefined;
                var r: [64]u8 = undefined;
                try w.print(":{o:0>6} {o:0>6} {s} {s} ", .{ c.old.mode, c.new.mode, o.hex(c.old, true, &l), o.hex(c.new, true, &r) });
            }
            try w.writeByte(c.status());
            if (c.move != .none) try w.print("{d:0>3}", .{c.score});
            try w.writeByte(if (o.zero) 0 else '\t');
            try o.name(c.path());
            if (c.move != .none) {
                try w.writeByte(if (o.zero) 0 else '\t');
                try o.name(c.new.path);
            }
        }
        try w.writeByte(o.term());
    }

    pub fn label(o: Output, prefix: Bytes, path: Bytes) !Bytes {
        var out: Writer.Allocating = .init(o.a);
        try quoted(&out.writer, try std.mem.concat(o.a, u8, &.{ prefix, path }), o.high);
        return out.written();
    }

    fn header(w: *Writer, sign: Bytes, path: Bytes) !void {
        try w.print("{s} {s}", .{ sign, path });
        if (path[0] != '"' and std.mem.indexOfScalar(u8, path, ' ') != null) try w.writeByte('\t');
        try w.writeByte('\n');
    }

    fn patch(o: Output, c: *Change) !void {
        const w = o.w;
        if (o.sub_format != .short and o.sub_state != null and (c.old.mode == 0o160000 or c.new.mode == 0o160000)) return sm.patch(o.sub_state.?, c.*, o.sub_format);
        const left = try o.label(o.src, if (c.old.mode == 0) c.new.path else c.old.path);
        const right = try o.label(o.dst, if (c.new.mode == 0) c.old.path else c.new.path);
        try w.print("diff --git {s} {s}\n", .{ left, right });
        if (c.old.mode == 0) {
            try w.print("new file mode {o}\n", .{c.new.mode});
        } else if (c.new.mode == 0) {
            try w.print("deleted file mode {o}\n", .{c.old.mode});
        } else if (c.old.mode != c.new.mode) {
            try w.print("old mode {o}\nnew mode {o}\n", .{ c.old.mode, c.new.mode });
        }
        if (c.move != .none) {
            try w.print("similarity index {d}%\n{t} from {s}\n{t} to {s}\n", .{ c.score, c.move, try o.label("", c.old.path), c.move, try o.label("", c.new.path) });
        }
        if (c.old.oid.eql(c.new.oid) and !c.new.sub.dirty() and !c.old.sub.dirty()) return;
        if (!c.old.oid.eql(c.new.oid) and !((c.old.stdin and c.new.mode == 0) or (c.new.stdin and c.old.mode == 0))) {
            var l: [64]u8 = undefined;
            var r: [64]u8 = undefined;
            try w.print("index {s}..{s}", .{ o.hex(c.old, false, &l), o.hex(c.new, false, &r) });
            if (c.old.mode == c.new.mode) try w.print(" {o}", .{c.old.mode});
            try w.writeByte('\n');
        }
        const x = try c.old.load(o.repo);
        const y = try c.new.load(o.repo);
        if (x.len == 0 and y.len == 0) return;
        const from = if (c.old.mode == 0) "/dev/null" else left;
        const to = if (c.new.mode == 0) "/dev/null" else right;
        if (!o.text and c.isBinary(x, y)) {
            try w.print("Binary files {s} and {s} differ\n", .{ from, to });
            return;
        }
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const script = try diff.compare(scratch.allocator(), x, y, o.lines);
        if (script.edits.len == 0) return;
        try header(w, "---", from);
        try header(w, "+++", to);
        try script.unified(w, o.lines);
    }

    pub fn show(o: Output, changes: []Change) !void {
        const fmt = o.fmt;
        if (fmt.raw or fmt.names or fmt.status) {
            for (changes) |c| try o.record(c);
            if (fmt.names or fmt.status) return;
        }
        var emitted = fmt.raw;
        if (fmt.stats() and try stat_mod.show(o, changes)) emitted = true;
        if (fmt.summary and try stat_mod.summary(o, changes)) emitted = true;
        if (!fmt.patch) return;
        if (emitted) try o.w.writeByte(o.term());
        for (changes) |*c| {
            if (c.same() or c.old.mode == 0o40000 or c.new.mode == 0o40000) continue;
            if (c.status() == 'T') {
                var del = Change{ .old = c.old, .new = File.missing(c.old.path, c.old.oid.algo) };
                var add = Change{ .old = File.missing(c.new.path, c.new.oid.algo), .new = c.new };
                try o.patch(&del);
                try o.patch(&add);
            } else try o.patch(c);
        }
    }
};
