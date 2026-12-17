//! Display an unresolved path by aligning both parents to working lines.
const std = @import("std");
const diff = @import("diff.zig");
const co = @import("checkout_branch.zig");
const State = @import("cmd_index.zig").State;
const Entry = @import("index.zig").Entry;
const Output = @import("diff_output.zig").Output;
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
    const st = try s.stat(path, parents[2]);
    const w = o.w;
    const change = !cached and parents[2] != null and try s.changed(parents[2].?.*, st);
    if (o.fmt.names or o.fmt.status) {
        if (o.fmt.status) try w.print("U{c}", .{if (o.zero) @as(u8, 0) else '\t'});
        try w.print("{s}{c}", .{ path, o.term() });
        if (change) {
            if (o.fmt.status) try w.print("{c}{c}", .{ if (st == null) @as(u8, 'D') else 'M', if (o.zero) @as(u8, 0) else '\t' });
            try w.print("{s}{c}", .{ path, o.term() });
        }
        return;
    }
    if (cached or parents[2] == null or parents[3] == null or st == null or st.?.mode == 0o040000) return w.print("* Unmerged path {s}\n", .{path});
    const data = try s.content(path, st.?.mode);
    const left = parents[2].?;
    const right = parents[3].?;
    try w.print("diff --cc {s}\nindex {s},{s}..0000000\n", .{ path, co.short(s, left.oid), co.short(s, right.oid) });
    if (diff.binary(data)) return w.writeAll("Binary files differ\n");
    try w.print("--- a/{s}\n+++ b/{s}\n", .{ path, path });
    const a = s.ctx.gpa;
    var rows: []Row = &.{};
    var lines: []const Str = &.{};
    for ([2]*Entry{ left, right }, 0..) |p, k| {
        const parent = try s.repo.readObject(&p.oid);
        const script = try diff.compare(a, parent.data, data, o.lines);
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
