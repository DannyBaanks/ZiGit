//! Display an unresolved path by aligning both parents to working lines.
const std = @import("std");
const diff = @import("diff.zig");
const co = @import("checkout_branch.zig");
const State = @import("cmd_index.zig").State;
const Entry = @import("index.zig").Entry;
const output = @import("diff_output.zig");
const Output = output.Output;
const Str = []const u8;
const Row = struct {
    prefix: [2]u8 = .{ ' ', ' ' },
    deleted: [2][]const Str = .{ &.{}, &.{} },
    fn changed(row: Row) bool {
        return row.prefix[0] != ' ' or row.prefix[1] != ' ' or row.deleted[0].len + row.deleted[1].len > 0;
    }
};
pub fn show(s: *State, o: Output, path: Str, cached: bool) !void {
    var parents: [4]?*Entry = @splat(null);
    for (s.idx.entries.items[s.idx.lower(path)..]) |*e| {
        if (!std.mem.eql(u8, e.path, path)) break;
        parents[e.stage] = e;
    }
    const st = if (cached) null else try s.stat(path, parents[2]);
    const w = o.w;
    const change = !cached and parents[2] != null and try s.changed(parents[2].?.*, st);
    const label = if (o.zero) path else try o.label("", path);
    const separator: u8 = if (o.zero) 0 else '\t';
    if (o.fmt.raw or o.fmt.names or o.fmt.status or o.fmt.stats()) {
        const old = if (parents[2]) |entry| output.File{ .path = path, .mode = entry.stat.mode, .oid = entry.oid } else output.File.missing(path, s.repo.algo);
        const mode = if (st) |stat| stat.mode else 0;
        if (o.fmt.raw) {
            const zero = @import("object.zig").Oid{ .algo = s.repo.algo };
            var buf: [64]u8 = undefined;
            var zbuf: [64]u8 = undefined;
            const z = zero.hex(&zbuf)[0..@min(o.raw_len, s.repo.algo.hexLen())];
            const previous = if (cached and old.mode != 0) @import("refs.zig").abbrev(s.repo, old.oid, o.raw_len, &buf) else z;
            try w.print(":{o:0>6} {o:0>6} {s} {s} U{c}{s}{c}", .{ if (cached) old.mode else 0, mode, previous, z, separator, label, o.term() });
        } else if (o.fmt.names or o.fmt.status) {
            if (o.fmt.status) try w.print("U{c}", .{separator});
            try w.print("{s}{c}", .{ label, o.term() });
        }
        if (o.fmt.num) try w.print("0\t0\t{s}{c}", .{ label, o.term() });
        if (o.fmt.stat) try w.print(" {s} | Unmerged\n", .{label});
        if (change and mode != 0o040000) {
            const new = if (mode == 0) output.File.missing(path, s.repo.algo) else output.File.disk(path, mode, s.repo.algo, try s.content(path, mode));
            var records = [_]output.Change{.{ .old = old, .new = new }};
            var detail = o;
            detail.fmt.patch = false;
            try detail.show(&records);
        } else if (o.fmt.short or o.fmt.stat) try w.writeAll(" 0 files changed\n");
        if (!o.fmt.patch) return;
    }
    const links = st != null and st.?.mode == 0o040000 and parents[2] != null and parents[3] != null and parents[2].?.stat.mode == 0o160000 and parents[3].?.stat.mode == 0o160000;
    if (!links and (cached or parents[2] == null or parents[3] == null or st == null or st.?.mode == 0o040000)) return w.print("* Unmerged path {s}\n", .{path});
    var current = output.File{ .mode = 0o160000, .path = path, .oid = .{ .algo = s.repo.algo } };
    if (links) current.oid = try @import("scale_gitlink.zig").head(s, path) orelse current.oid;
    const data = if (links) try current.load(s.repo) else try s.content(path, st.?.mode);
    const left = parents[2].?;
    const right = parents[3].?;
    try w.print("diff --cc {s}\nindex {s},{s}..0000000\n", .{ path, co.short(s, left.oid), co.short(s, right.oid) });
    if (diff.binary(data)) return w.writeAll("Binary files differ\n");
    try w.print("--- a/{s}\n+++ b/{s}\n", .{ path, path });
    const a = s.ctx.gpa;
    var rows: []Row = &.{};
    var lines: []const Str = &.{};
    for ([2]*Entry{ left, right }, 0..) |p, k| {
        var parent = output.File{ .mode = p.stat.mode, .path = path, .oid = p.oid };
        const script = try diff.compare(a, try parent.load(s.repo), data, o.lines);
        if (k == 0) {
            lines = script.lines[1];
            rows = try a.alloc(Row, lines.len + 1);
            @memset(rows, .{});
        }
        if (script.edits.len == 0) return;
        for (script.edits) |e| {
            rows[e.start[1]].deleted[k] = script.lines[0][e.start[0]..e.end[0]];
            for (rows[e.start[1]..e.end[1]]) |*row| row.prefix[k] = '+';
        }
    }
    var i: usize = 0;
    var counts = [2]usize{ 0, 0 };
    var previous: usize = 0;
    while (i < rows.len) {
        if (!rows[i].changed()) {
            i += 1;
            continue;
        }
        const start = i -| o.lines.context;
        var end = @min(lines.len, i +| o.lines.context +| 1);
        i += 1;
        while (i < rows.len and i <= end +| o.lines.context) : (i += 1) if (rows[i].changed()) {
            end = @min(lines.len, i +| o.lines.context +| 1);
        };
        var sizes = [2]usize{ 0, 0 };
        for (rows[start..@min(rows.len, end + 1)], start..) |row, j| for (0..2) |k| {
            sizes[k] += row.deleted[k].len + @as(usize, @intFromBool(j < end and row.prefix[k] == ' '));
        };
        try w.writeAll("@@@");
        for (0..2) |k| {
            try w.print(" -{d},{d}", .{ start - previous + counts[k] + 1, sizes[k] });
            counts[k] += start - previous + sizes[k];
        }
        previous = end;
        try w.print(" +{d},{d} @@@\n", .{ start + 1, end - start });
        for (rows[start..@min(rows.len, end + 1)], start..) |row, j| {
            for (row.deleted, 0..) |lost, k| for (lost) |l| try w.print("{s}{s}", .{ if (k == 0) "- " else " -", l });
            if (j < end) try w.print("{s}{s}", .{ row.prefix, lines[j] });
        }
    }
}
