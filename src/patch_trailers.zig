//! Interpret only the final qualifying paragraph. Keep comments, blank
//! lines and any patch after it byte-for-byte outside the trailer list.
const std = @import("std");
const mem = std.mem;
const patch = @import("patch.zig");
const eq = patch.eq;
const starts = patch.starts;
const same = std.ascii.eqlIgnoreCase;
const Str = []const u8;
const State = @import("cmd_index.zig").State;
const option = @import("cmd_patch.zig").option;
const space = " \t\n\r";
const Policy = struct { where: ?Str = null, exists: ?Str = null, missing: ?Str = null };
const Add = struct { text: Str, policy: Policy };
const Item = struct {
    key: Str = "",
    value: Str,
    label: ?Str = null,
    section: ?Str = null,
    fn equal(x: Item, y: Item) bool {
        return same(x.key, y.key) and same(x.value, y.value);
    }
    fn get(x: Item, s: *State, name: Str, default: Str) Str {
        if (x.section) |section| if (s.cfg.get(section, name)) |v| return v;
        return s.cfg.get("trailer", name) orelse default;
    }
};
const Items = std.ArrayList(Item);
const Trailers = struct {
    s: *State,
    sep: Str,
    comment: u8 = '#',
    only: bool = false,
    input: bool = false,
    unfold: bool = false,
    trim: bool = false,
    divider: bool = true,
    adds: std.ArrayList(Add) = .empty,
    fn token(t: Trailers, raw: Str, argument: bool) ?Item {
        const sep = for (raw, 0..) |ch, i| {
            if ((argument and ch == '=') or mem.indexOfScalar(u8, t.sep, ch) != null) break i;
        } else raw.len;
        const key = mem.trim(u8, raw[0..sep], space);
        if (key.len == 0) return null;
        if (!argument) {
            if (sep == raw.len or std.ascii.isWhitespace(raw[0])) return null;
            for (key) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return null;
        }
        var item: Item = .{ .key = key, .value = if (sep == raw.len) "" else mem.trim(u8, raw[sep + 1 ..], space) };
        for (t.s.cfg.entries.items) |e| {
            if (!starts(e.section, "trailer.")) continue;
            const alias = e.section["trailer.".len..];
            const name = t.s.cfg.get(e.section, "key") orelse alias;
            const base = mem.trimEnd(u8, mem.trimEnd(u8, name, space), t.sep);
            if (!same(alias, key) and !same(base, key)) continue;
            item.section = e.section;
            item.key = base;
            if (base.len < mem.trimEnd(u8, name, space).len) item.label = name;
            break;
        }
        return item;
    }
    fn add(t: Trailers, list: *Items, arg: Add) !void {
        const x = t.token(arg.text, true) orelse {
            try t.s.ctx.err.print("error: empty trailer token in trailer '{s}'\n", .{arg.text});
            return;
        };
        const where = arg.policy.where orelse x.get(t.s, "where", "end");
        const exists = arg.policy.exists orelse x.get(t.s, "ifexists", "addIfDifferentNeighbor");
        const missing = arg.policy.missing orelse x.get(t.s, "ifmissing", "add");
        const beginning = same(where, "start") or same(where, "before");
        var match: ?usize = null;
        for (list.items, 0..) |y, i| {
            const len = @min(x.key.len, y.key.len);
            if (len == 0 or !same(x.key[0..len], y.key[0..len])) continue;
            if (match == null or !beginning) match = i;
            if (same(exists, "addIfDifferent") and x.equal(y)) return;
        }
        var pos: usize = if (beginning) 0 else list.items.len;
        if (match) |i| {
            if (same(exists, "doNothing")) return;
            if (same(where, "before")) pos = i;
            if (same(where, "after")) pos = i + 1;
            if (same(exists, "addIfDifferentNeighbor")) {
                const neighbor = if (beginning) pos else pos -| 1;
                if (neighbor < list.items.len and x.equal(list.items[neighbor])) return;
            }
            if (same(exists, "replace")) {
                _ = list.orderedRemove(i);
                if (pos > i) pos -= 1;
            }
        } else if (same(missing, "doNothing")) return;
        try list.insert(t.s.ctx.gpa, pos, x);
    }
    fn process(t: Trailers, raw: Str) !Str {
        const a = t.s.ctx.gpa;
        const lines = try patch.split(a, raw);
        var end = lines.len;
        for (lines, 0..) |l, i| {
            const cut = l[0] == t.comment and mem.indexOf(u8, l, "------------------------ >8 ------------------------") != null;
            if (cut or eq(patch.chomp(l), "Conflicts:") or (t.divider and (eq(patch.chomp(l), "---") or starts(l, "--- ") or starts(l, "---\t")))) {
                end = i;
                break;
            }
        }
        while (end != 0 and (lines[end - 1][0] == t.comment or mem.trim(u8, lines[end - 1], space).len == 0)) end -= 1;
        var begin = end;
        while (begin != 0 and mem.trim(u8, lines[begin - 1], space).len != 0) begin -= 1;
        var items: Items = .empty;
        var known = false;
        var count: usize = 0;
        if (begin != 0) for (lines[begin..end]) |line| {
            if (line[0] == t.comment) continue;
            const l = patch.chomp(line);
            if (t.token(l, false)) |x| {
                if (x.section != null or same(x.key, "Signed-off-by")) known = true;
                try items.append(a, x);
                count += 1;
            } else if (l.len > 0 and std.ascii.isWhitespace(l[0]) and items.items.len != 0 and items.getLast().key.len != 0) {
                const prev = &items.items[items.items.len - 1];
                prev.value = try mem.concat(a, u8, &.{ prev.value, if (t.unfold and prev.value.len == 0) "" else if (t.unfold) " " else "\n", if (t.unfold) mem.trimStart(u8, l, space) else l });
            } else {
                if (starts(l, "(cherry picked from commit ")) {
                    known = true;
                    count += 1;
                }
                try items.append(a, .{ .value = l });
            }
        };
        if (count == 0 or (count < items.items.len and (!known or count * 4 < items.items.len))) {
            begin = end;
            items.clearRetainingCapacity();
        }
        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        if (!t.only) {
            for (lines[0..begin]) |l| try w.writeAll(l);
            if (begin == 0 or mem.trim(u8, lines[begin - 1], space).len != 0) try w.writeByte('\n');
        }
        if (!t.input) for (t.adds.items) |arg| try t.add(&items, arg);
        for (items.items) |item| {
            if (item.key.len == 0) {
                if (!t.only) try w.print("{s}\n", .{item.value});
                continue;
            }
            if (t.trim and mem.trim(u8, item.value, space).len == 0) continue;
            if (item.label) |label| try w.writeAll(label) else try w.print("{s}{c} ", .{ item.key, t.sep[0] });
            try w.print("{s}\n", .{item.value});
        }
        if (!t.only) for (lines[end..]) |l| try w.writeAll(l);
        return out.written();
    }
};
pub fn run(s: *State, args: []const [:0]const u8) !u8 {
    const c = s.ctx;
    const sep = s.cfg.get("trailer", "separators") orelse ":";
    var t: Trailers = .{ .s = s, .sep = if (sep.len == 0) ":" else sep };
    if (s.cfg.get("core", "commentchar")) |v| if (v.len == 1) {
        t.comment = v[0];
    };
    var policy: Policy = .{};
    var paths: std.ArrayList(Str) = .empty;
    var inplace = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--parse")) {
            t.only = true;
            t.input = true;
            t.unfold = true;
        } else if (eq(arg, "--only-input")) {
            t.input = true;
        } else if (eq(arg, "--only-trailers")) {
            t.only = true;
        } else if (eq(arg, "--unfold")) {
            t.unfold = true;
        } else if (eq(arg, "--trim-empty")) {
            t.trim = true;
        } else if (eq(arg, "--no-divider")) {
            t.divider = false;
        } else if (eq(arg, "--in-place")) {
            inplace = true;
        } else if (eq(arg, "--no-where")) {
            policy.where = null;
        } else if (eq(arg, "--no-if-exists")) {
            policy.exists = null;
        } else if (eq(arg, "--no-if-missing")) {
            policy.missing = null;
        } else if (try option(args, &i, "--where")) |v| {
            policy.where = v;
        } else if (try option(args, &i, "--if-exists")) |v| {
            policy.exists = v;
        } else if (try option(args, &i, "--if-missing")) |v| {
            policy.missing = v;
        } else if (try option(args, &i, "--trailer")) |v| {
            try t.adds.append(c.gpa, .{ .policy = policy, .text = v });
        } else if (eq(arg, "--")) {
            for (args[i + 1 ..]) |p| try paths.append(c.gpa, p);
            break;
        } else if (starts(arg, "-")) c.usage("git interpret-trailers [<options>] [<file>...]") else try paths.append(c.gpa, arg);
    }
    if (t.input and t.adds.items.len != 0) return error.Usage;
    if (paths.items.len == 0) {
        if (inplace) return s.fatal("no input file given for in-place editing", .{});
        try c.out.writeAll(try t.process(c.readStdin()));
    }
    for (paths.items) |path| {
        const dir = std.Io.Dir.cwd();
        const data = try dir.readFileAlloc(c.io, path, c.gpa, .unlimited);
        const out = try t.process(data);
        if (!inplace) {
            try c.out.writeAll(out);
            continue;
        }
        const st = try dir.statFile(c.io, path, .{ .follow_symlinks = false });
        if (st.kind != .file) return s.fatal("file {s} is not a regular file", .{path});
        var lock = try @import("index.zig").Lock.acquire(c.io, try mem.concat(c.gpa, u8, &.{ path, ".lock" }), path);
        defer lock.deinit(c.io);
        try lock.file.setPermissions(c.io, st.permissions);
        try lock.commit(c.io, out);
    }
    return 0;
}
