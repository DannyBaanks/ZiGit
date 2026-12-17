//! Propagate a bit per branch in descendant-first order. Keep the
//! nearest explicit name, counting first-parent steps separately.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;
const Args = @import("cmd_hist2.zig").Args;
const State = @import("cmd_index.zig").State;
const Oid = @import("object.zig").Oid;
const hist = @import("history.zig");
const starts = hist.starts;
const eq = hist.eq;
const branch = @import("checkout_branch.zig");
const fmt = branch.fmt;
const log = @import("log.zig");
const refs = @import("refs.zig");
const Tip = struct {
    name: Str,
    id: Oid,
    current: bool,
    detail: ?Str = null,
    fn less(_: void, x: Tip, y: Tip) bool {
        return @import("plumbing_refs.zig").versionOrder(x.name, y.name) == .lt;
    }
};
const Row = struct {
    mask: u32 = 0,
    name: Str = "",
    depth: usize = 0,
    distance: usize = 0,
    fn label(row: Row, s: *State) Str {
        return switch (row.depth) {
            0 => row.name,
            1 => fmt(s, "{s}^", .{row.name}),
            else => fmt(s, "{s}~{d}", .{ row.name, row.depth }),
        };
    }
};
const Options = struct {
    s: *State,
    current: Str,
    tips: std.ArrayList(Tip) = .empty,
    all: bool = false,
    remote: bool = false,
    include: bool = false,
    sparse: bool = false,
    topics: bool = false,
    color: bool = false,
    names: bool = true,
    sha: bool = false,
    order: log.Order = .topo,
    extra: usize = 0,
    mode: enum { history, list, base, independent } = .history,
    reflog: ?usize = null,
    fn readLog(o: *Options, limit: usize) !void {
        if (o.all or o.remote or o.include or o.tips.items.len > 1 or (o.mode != .list and o.mode != .history)) return error.Usage;
        const s = o.s;
        const label = if (o.tips.items.len == 1) o.tips.items[0].name else branch.full(s, o.current);
        var store = refs.Store{ .repo = s.repo };
        const ref = store.lookup(label) orelse return error.MissingRef;
        const data = try s.repo.commonDir().readFileAlloc(s.ctx.io, fmt(s, "logs/{s}", .{ref.name}), s.ctx.gpa, .unlimited);
        const dates = @import("log_date.zig");
        const now = if (s.ctx.env.get("GIT_TEST_DATE_NOW")) |stamp| try std.fmt.parseInt(u64, stamp, 10) else dates.now(s.ctx);
        o.tips.clearRetainingCapacity();
        var lines = mem.splitBackwardsScalar(u8, mem.trimEnd(u8, data, "\n"), '\n');
        const size = s.repo.algo.hexLen();
        var previous: ?Str = null;
        while (lines.next()) |line| {
            if (line.len < 2 * size + 2 or o.tips.items.len >= @min(limit, 29)) break;
            const tab = mem.indexOfScalar(u8, line, '\t') orelse continue;
            const detail = previous orelse line;
            previous = line;
            const stamp = (try log.identity(line[2 * size + 2 .. tab])).date;
            const ago = try dates.relative(s.ctx.gpa, try std.fmt.parseInt(u64, mem.sliceTo(stamp, ' '), 10), now);
            try o.tips.append(s.ctx.gpa, .{ .id = try Oid.parseHex(s.repo.algo, line[size + 1 ..][0..size]), .name = fmt(s, "{s}@{{{d}}}", .{ label, o.tips.items.len }), .current = false, .detail = fmt(s, "({s}) {s}", .{ ago, detail[(mem.indexOfScalar(u8, detail, '\t') orelse continue) + 1 ..] }) });
        }
    }
    fn add(o: *Options, name: Str) !void {
        const s = o.s;
        for (o.tips.items) |tip| if (eq(name, tip.name)) return;
        if (o.tips.items.len == 29) return s.fatal("too many refs", .{});
        const id = branch.commit(s, name) catch return s.fatal("bad sha1 reference {s}", .{name});
        const current = eq(o.current, name) or (starts(name, "refs/heads/") and eq(o.current, name[11..]));
        try o.tips.append(s.ctx.gpa, .{ .name = name, .id = id, .current = current });
    }
    fn collect(o: *Options, pattern: ?Str) !void {
        var store = refs.Store{ .repo = o.s.repo };
        const begin = o.tips.items.len;
        const re = if (pattern) |arg| try hist.glob(o.s.ctx.gpa, arg) else null;
        for (try store.list()) |ref| {
            const local = starts(ref.name, "refs/heads/");
            const remote = starts(ref.name, "refs/remotes/");
            if (!local and !remote and (pattern == null or !starts(ref.name, "refs/tags/"))) continue;
            const name = if (local) ref.name[11..] else ref.name[5..];
            if (re) |regex| {
                if (!regex.matches(name) and !regex.matches(ref.name) and !regex.matches(std.fs.path.basename(name))) continue;
            } else if (!o.all and o.remote != remote) continue;
            try o.add(name);
        }
        mem.sort(Tip, o.tips.items[begin..], {}, Tip.less);
    }
    fn parse(o: *Options, v: Str) !void {
        if (eq(v, "-g") or eq(v, "--reflog") or starts(v, "--reflog=")) {
            o.reflog = if (v.len <= 8) 4 else try std.fmt.parseInt(usize, v[9..], 10);
            return;
        }
        if (eq(v, "--all") or eq(v, "-a")) {
            o.all = true;
            return;
        }
        if (eq(v, "--remotes") or eq(v, "-r")) {
            o.remote = true;
            return;
        }
        if (eq(v, "--current")) {
            o.include = true;
            return;
        }
        if (eq(v, "--sparse") or eq(v, "--no-sparse")) {
            o.sparse = eq(v, "--sparse");
            return;
        }
        if (eq(v, "--topics")) {
            o.topics = true;
            return;
        }
        if (eq(v, "--color") or starts(v, "--color=") or eq(v, "--no-color")) {
            o.color = eq(v, "--color") or eq(v, "--color=always");
            return;
        }
        if (eq(v, "--no-name")) {
            o.names = false;
            return;
        }
        if (eq(v, "--sha1-name")) {
            o.sha = true;
            return;
        }
        if (eq(v, "--topo-order") or eq(v, "--date-order")) {
            o.order = if (eq(v, "--date-order")) .date else .topo;
            return;
        }
        if (eq(v, "--more")) {
            o.extra = 1;
            return;
        }
        if (starts(v, "--more=") and !starts(v, "--more=-")) {
            o.extra = try std.fmt.parseInt(usize, v[7..], 10);
            return;
        }
        if (eq(v, "--list") or starts(v, "--more=-") or eq(v, "--merge-base") or eq(v, "--independent")) {
            if (o.mode != .history) return error.Usage;
            o.mode = if (eq(v, "--merge-base")) .base else if (eq(v, "--independent")) .independent else .list;
            return;
        }
        if (starts(v, "-")) {
            try o.s.ctx.err.print("error: unknown option '{s}'\n", .{mem.trimStart(u8, v, "-")});
            return error.Usage;
        }
        if (mem.indexOfAny(u8, v, "*?[") != null) return o.collect(v);
        return o.add(v);
    }
    fn symbol(o: *Options, i: usize, ch: u8) !void {
        const w = o.s.ctx.out;
        if (!o.color or ch == ' ') return w.writeByte(ch);
        try w.print("\x1b[{s}{d}m{c}\x1b[m", .{ if (i % 12 >= 6) @as(Str, "1;") else "", 31 + i % 6, ch });
    }
};
fn subject(s: *State, rec: *const log.Record) !Str {
    return (try log.Message.parse(s.ctx.gpa, rec.message)).subject;
}
pub fn run(s: *State, args: Args) !void {
    const a = s.ctx.gpa;
    const w = s.ctx.out;
    var o = Options{ .s = s, .current = try branch.current(s) orelse "" };
    if (args.len == 0) for (s.cfg.entries.items) |e| {
        if (std.ascii.eqlIgnoreCase(e.section, "showbranch") and std.ascii.eqlIgnoreCase(e.key, "default")) try o.parse(e.value);
    };
    for (args) |arg| try o.parse(arg);
    if (o.reflog) |count| try o.readLog(count) else if (o.tips.items.len == 0 or o.all or o.remote) try o.collect(null);
    if (o.include and o.current.len != 0) try o.add(o.current);
    const tips = o.tips.items;
    if (tips.len == 0) return s.ctx.err.writeAll("No revs to be shown.\n");
    if (o.mode == .base or o.mode == .independent) {
        const ids = try a.alloc(Oid, tips.len);
        for (tips, ids) |tip, *id| id.* = tip.id;
        const bases = try @import("merge_base.zig").bases(s.repo, ids, if (o.mode == .base) .octopus else .independent);
        for (bases) |id| try w.print("{s}\n", .{@import("merge.zig").hex(s, id)});
        if (bases.len == 0) s.ctx.exit(1);
        return;
    }
    var rows: std.AutoHashMapUnmanaged(Oid, Row) = .empty;
    var walker = log.Walker{ .repo = s.repo };
    for (tips, 0..) |tip, k| {
        const entry = try rows.getOrPut(a, tip.id);
        if (!entry.found_existing) entry.value_ptr.* = .{ .name = tip.name };
        entry.value_ptr.mask |= @as(u32, 1) << @intCast(k);
        try walker.include(tip.id);
        if (o.mode == .list or tips.len > 1) {
            if (o.mode == .list) try w.writeByte(if (tip.current) '*' else ' ') else {
                try w.splatByteAll(' ', k);
                try o.symbol(k, if (tip.current) '*' else '!');
            }
            const rec = try log.Record.read(s.repo, tip.id);
            try w.print(" [{s}] {s}\n", .{ tip.name, tip.detail orelse try subject(s, &rec) });
        }
    }
    if (o.mode == .list) return;
    if (tips.len > 1) {
        try w.splatByteAll('-', tips.len);
        try w.writeByte('\n');
    }
    const all = (@as(u32, 1) << @intCast(tips.len)) - 1;
    for (try walker.walk(.{ .order = o.order })) |rec| {
        const row = rows.get(rec.oid).?;
        const common = row.mask == all;
        const multi = rec.parents.len > 1;
        const hidden = (o.topics and row.mask & 1 != 0 and !common) or (!o.sparse and multi and row.distance > 0 and @popCount(row.mask) == 1);
        if (!hidden) {
            if (tips.len > 1) {
                for (tips, 0..) |tip, k| {
                    const ch: u8 = if (row.mask & (@as(u32, 1) << @intCast(k)) == 0) ' ' else if (multi) '-' else if (tip.current) '*' else '+';
                    try o.symbol(k, ch);
                }
                try w.writeByte(' ');
            }
            if (o.names) try w.print("[{s}] ", .{if (o.sha) branch.short(s, rec.oid) else row.label(s)});
            try w.print("{s}\n", .{try subject(s, rec)});
            if (common) {
                if (o.extra == 0) break;
                o.extra -= 1;
            }
        }
        for (rec.parents, 1..) |id, p| {
            const parent = try rows.getOrPut(a, id);
            if (!parent.found_existing) parent.value_ptr.* = .{};
            const target = parent.value_ptr;
            if (target.mask == 0 or target.distance > row.distance + 1) {
                target.name = if (p == 1) row.name else fmt(s, "{s}^{d}", .{ row.label(s), p });
                target.depth = if (p == 1) row.depth + 1 else 0;
                target.distance = row.distance + 1;
            }
            target.mask |= row.mask;
        }
    }
}
