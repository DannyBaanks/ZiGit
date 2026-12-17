//! Compare patch series in mail order. Keep the display text separate
//! from the patch portion used to pair commits across rebases.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;
const State = @import("cmd_index.zig").State;
const fmt = @import("checkout_branch.zig").fmt;
const log = @import("log.zig");
const refs = @import("refs.zig");
const m = @import("merge.zig");
const diff = @import("diff.zig");
const Writer = std.Io.Writer;
const eq = @import("patch.zig").eq;
const starts = @import("patch.zig").starts;
const Options = struct {
    factor: usize = 60,
    abbrev: usize = 7,
    context: usize = 3,
    left: bool = false,
    right: bool = false,
    mode: enum { patch, stat, summary } = .patch,
    paths: []const [:0]const u8 = &.{},
};
const Patch = struct {
    hash: Str,
    subject: Str,
    text: Str,
    body: Str,
    partner: ?usize = null,
    fn cost(p: Patch, o: Options) i64 {
        return @intCast(mem.countScalar(u8, p.body, '\n') * o.factor / 100);
    }
};
fn series(s: *State, range: Str, o: Options) ![]Patch {
    const a = s.ctx.gpa;
    var store = refs.Store{ .repo = s.repo };
    var set = @import("history.zig").Set{ .store = &store, .err = s.ctx.err };
    if (mem.indexOf(u8, range, "^{/") != null or (mem.indexOf(u8, range, "..") == null and !mem.endsWith(u8, range, "^!") and mem.indexOf(u8, range, "^-") == null)) s.ctx.die("not a commit range: '{s}'", .{range});
    try set.parse(range);
    var walker = log.Walker{ .repo = s.repo };
    for (set.tips.items) |tip| {
        const id = try refs.peel(s.repo, tip.id, .commit);
        if (tip.negative) try walker.exclude(id) else try walker.include(id);
    }
    var result: std.ArrayList(Patch) = .empty;
    for (try walker.walk(.{ .reverse = true, .merges = false })) |rec| {
        var out: Writer.Allocating = .init(a);
        const w = &out.writer;
        try w.print(" ## Metadata ##\nAuthor: {s} <{s}>\n\n ## Commit message ##\n", .{ rec.author.name, rec.author.email });
        var msg = mem.splitScalar(u8, mem.trimEnd(u8, rec.message, "\n"), '\n');
        while (msg.next()) |line| {
            if (line.len > 0) try w.print("    {s}", .{line});
            try w.writeByte('\n');
        }
        const offset = out.written().len;
        const base = try m.tree(s, if (rec.parents.len == 0) null else rec.parents[0]);
        const changes = try m.moves(s, base, try m.tree(s, rec.tree), .{ .repo = s.repo, .a = a, .w = w });
        for (changes) |*c| {
            if (c.suppressed) continue;
            if (o.paths.len != 0) {
                for (o.paths) |arg| {
                    const p = try s.normalize(arg);
                    if (eq(p, c.path()) or starts(c.path(), fmt(s, "{s}/", .{p}))) break;
                } else continue;
            }
            const path = c.path();
            try w.print("\n ## {s}", .{path});
            switch (c.status()) {
                'A' => try w.writeAll(" (new)"),
                'D' => try w.writeAll(" (deleted)"),
                'R' => try w.print(" => {s}", .{c.new.path}),
                else => if (c.old.mode != c.new.mode) try w.print(" (mode change {o} => {o})", .{ c.old.mode, c.new.mode }),
            }
            try w.writeAll(" ##\n");
            const l = try c.old.load(s.repo);
            const r = try c.new.load(s.repo);
            if (c.isBinary(l, r)) {
                try w.writeAll("Binary files differ\n");
                continue;
            }
            var inner: Writer.Allocating = .init(a);
            try (try diff.compare(a, l, r, .{})).unified(&inner.writer, .{});
            for (try diff.split(a, inner.written())) |line| {
                if (starts(line, "@@ ")) {
                    const end = (mem.indexOf(u8, line, " @@") orelse return error.BadHunk) + 3;
                    if (line[end] == ' ') try w.print("@@ {s}: {s}", .{ path, line[end + 1 ..] }) else try w.writeAll("@@\n");
                } else try w.writeAll(line);
            }
        }
        if (o.paths.len != 0 and offset == out.written().len) continue;
        var buf: [64]u8 = undefined;
        try result.append(a, .{ .hash = try a.dupe(u8, refs.abbrev(s.repo, rec.oid, o.abbrev, &buf)), .subject = (try log.Message.parse(a, rec.message)).subject, .text = out.written(), .body = out.written()[@min(offset + 1, out.written().len)..] });
    }
    return result.items;
}

// Shortest augmenting paths for a rectangular assignment. Each left
// patch can choose a real right patch or a deletion. Subtract the cost
// of an insertion from real edges so unclaimed columns need no dummy row.
fn pair(a: mem.Allocator, left: []Patch, right: []Patch, o: Options) !void {
    var rows: std.ArrayList(usize) = .empty;
    var cols: std.ArrayList(usize) = .empty;
    for (left, 0..) |*l, i| {
        for (right, 0..) |*r, j| {
            if (r.partner == null and eq(l.body, r.body)) {
                l.partner = j;
                r.partner = i;
                break;
            }
        } else try rows.append(a, i);
    }
    for (right, 0..) |r, j| if (r.partner == null) try cols.append(a, j);
    const n = rows.items.len;
    const k = cols.items.len;
    if (n == 0 or k == 0) return;
    const width = k + n + 1;
    const cost = try a.alloc(i64, try std.math.mul(usize, n, k));
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    for (rows.items, 0..) |li, i| for (cols.items, 0..) |rj, j| {
        defer _ = scratch.reset(.retain_capacity);
        const script = try diff.compare(scratch.allocator(), left[li].body, right[rj].body, .{});
        var temp: Writer.Allocating = .init(scratch.allocator());
        try script.unified(&temp.writer, .{});
        cost[i * k + j] = @as(i64, @intCast(mem.countScalar(u8, temp.written(), '\n'))) - right[rj].cost(o);
    };
    const u = try a.alloc(i64, n + 1);
    @memset(u, 0);
    const v = try a.alloc(i64, width);
    @memset(v, 0);
    const owner = try a.alloc(usize, width);
    @memset(owner, 0);
    const pred = try a.alloc(usize, width);
    const seen = try a.alloc(bool, width);
    const dist = try a.alloc(i64, width);
    for (1..n + 1) |row| {
        owner[0] = row;
        @memset(seen, false);
        @memset(dist, std.math.maxInt(i64));
        var cur: usize = 0;
        while (owner[cur] != 0) {
            seen[cur] = true;
            const i = owner[cur];
            var next: usize = 0;
            for (1..width) |j| {
                if (seen[j]) continue;
                const edge = if (j <= k) cost[(i - 1) * k + j - 1] else left[rows.items[i - 1]].cost(o);
                const d = edge - u[i] - v[j];
                if (d < dist[j]) {
                    dist[j] = d;
                    pred[j] = cur;
                }
                if (dist[j] < dist[next]) next = j;
            }
            const delta = dist[next];
            for (0..width) |j| {
                if (seen[j]) {
                    u[owner[j]] += delta;
                    v[j] -= delta;
                } else dist[j] -= delta;
            }
            cur = next;
        }
        while (cur != 0) : (cur = pred[cur]) owner[cur] = owner[pred[cur]];
    }
    for (cols.items, 1..) |r, j| if (owner[j] != 0) {
        const l = rows.items[owner[j] - 1];
        left[l].partner = r;
        right[r].partner = l;
    };
}
fn heading(lines: []const Str) Str {
    var i = lines.len;
    while (i > 0) {
        i -= 1;
        const line = mem.trimEnd(u8, lines[i], "\n");
        if (starts(line, "@@ ")) return line[2..];
        if (starts(line, " ## ") and mem.endsWith(u8, line, " ##")) return line[3 .. line.len - 3];
    }
    return "";
}
fn show(w: *Writer, s: *State, o: Options, l: Patch, r: Patch) !void {
    if (o.mode == .summary or eq(l.text, r.text)) return;
    const script = try diff.compare(s.ctx.gpa, l.text, r.text, .{});
    if (o.mode == .stat) {
        const plus = script.added;
        const minus = script.deleted;
        try w.print("     a => b | {d} ", .{plus + minus});
        try w.splatByteAll('+', plus);
        try w.splatByteAll('-', minus);
        try w.writeAll("\n     1 file changed");
        if (plus > 0) try w.print(", {d} insertion{s}(+)", .{ plus, if (plus == 1) @as(Str, "") else "s" });
        if (minus > 0) try w.print(", {d} deletion{s}(-)", .{ minus, if (minus == 1) @as(Str, "") else "s" });
        return w.writeByte('\n');
    }
    var buf: Writer.Allocating = .init(s.ctx.gpa);
    try script.unified(&buf.writer, .{ .context = o.context });
    for (try diff.split(s.ctx.gpa, buf.written())) |line| {
        if (starts(line, "@@ -")) {
            const pos = try std.fmt.parseInt(usize, mem.sliceTo(mem.sliceTo(line[4..], ','), ' '), 10);
            try w.print("    @@{s}\n", .{heading(script.lines[0][0..pos -| 1])});
        } else try w.print("    {s}", .{line});
    }
}
fn label(s: *State, o: Options, p: []Patch, i: ?usize, width: usize) Str {
    const num = if (i) |idx| fmt(s, "{d}", .{idx + 1}) else "-";
    const hash = if (i) |idx| p[idx].hash else ("-" ** 64)[0..o.abbrev];
    return fmt(s, "{s}{s}:  {s}", .{ (" " ** 20)[0 .. width - num.len], num, hash });
}
pub fn run(ctx: *@import("main.zig").Ctx, args: []const [:0]const u8) !void {
    var repo = ctx.openRepo();
    var s = try @import("cmd_index.zig").initState(ctx, &repo, try std.process.currentPathAlloc(ctx.io, ctx.gpa));
    var rev: std.ArrayList(Str) = .empty;
    const option = @import("cmd_patch.zig").option;
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--")) {
            o.paths = args[i + 1 ..];
            break;
        }
        if (eq(arg, "--no-color") or eq(arg, "--no-dual-color") or eq(arg, "--no-notes") or starts(arg, "--submodule=")) continue;
        if (eq(arg, "--left-only")) o.left = true else if (eq(arg, "--right-only")) o.right = true else if (eq(arg, "-s") or eq(arg, "--no-patch")) o.mode = .summary else if (eq(arg, "--stat")) o.mode = .stat else if (try option(args, &i, "--creation-factor")) |v| {
            o.factor = try std.fmt.parseInt(u32, v, 10);
        } else if (try option(args, &i, "--abbrev")) |v| {
            o.abbrev = std.math.clamp(try std.fmt.parseInt(usize, v, 10), 4, repo.algo.hexLen());
        } else if (try option(args, &i, "-U")) |v| {
            o.context = try std.fmt.parseInt(u32, v, 10);
        } else if (starts(arg, "-")) return error.Usage else try rev.append(ctx.gpa, arg);
    }
    if (o.left and o.right) {
        try ctx.err.writeAll("error: options '--left-only' and '--right-only' cannot be used together\n");
        ctx.exit(129);
    }
    const v = rev.items;
    const ranges: [2]Str = switch (v.len) {
        1 => blk: {
            const at = mem.indexOf(u8, v[0], "...") orelse return error.Usage;
            const x = v[0][0..at];
            const y = v[0][at + 3 ..];
            break :blk .{ fmt(&s, "{s}..{s}", .{ y, x }), fmt(&s, "{s}..{s}", .{ x, y }) };
        },
        2 => .{ v[0], v[1] },
        3 => .{ fmt(&s, "{s}..{s}", .{ v[0], v[1] }), fmt(&s, "{s}..{s}", .{ v[0], v[2] }) },
        else => return error.Usage,
    };
    try render(&s, ctx.out, o, ranges);
}
pub fn commentary(s: *State, w: *Writer, prev: Str, version: Str, records: []const *const log.Record) !void {
    const v = std.fmt.parseInt(u32, version, 10) catch 0;
    if (v > 0) try w.print("Range-diff against v{d}:\n", .{v - 1}) else try w.writeAll("Range-diff:\n");
    const tip = m.hex(s, records[records.len - 1].oid);
    if (records[0].parents.len == 0) return error.NoRangeBase;
    const base = m.hex(s, records[0].parents[0]);
    const old = if (mem.indexOf(u8, prev, "..") != null) prev else fmt(s, "{s}..{s}", .{ tip, prev });
    const new = fmt(s, "{s}..{s}", .{ base, tip });
    try render(s, w, .{}, .{ old, new });
}
fn render(s: *State, w: *Writer, o: Options, ranges: [2]Str) !void {
    const l = try series(s, ranges[0], o);
    const r = try series(s, ranges[1], o);
    try pair(s.ctx.gpa, l, r, o);
    const width = fmt(s, "{d}", .{@max(l.len, r.len)}).len;
    var cursor: usize = 0;
    for (0..r.len + 1) |j| {
        while (cursor < l.len) : (cursor += 1) {
            if (l[cursor].partner) |p| {
                if (p >= j) break;
            } else if (!o.right) {
                try w.print("{s} < {s} {s}\n", .{ label(s, o, l, cursor, width), label(s, o, r, null, width), l[cursor].subject });
            }
        }
        if (j == r.len) break;
        const p = r[j].partner;
        if (p == null and o.left) continue;
        const sign: u8 = if (p) |idx| if (eq(l[idx].text, r[j].text)) '=' else '!' else '>';
        try w.print("{s} {c} {s} {s}\n", .{ label(s, o, l, p, width), sign, label(s, o, r, j, width), if (p) |idx| l[idx].subject else r[j].subject });
        if (p) |idx| try show(w, s, o, l[idx], r[j]);
    }
}
