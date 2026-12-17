const std = @import("std");
const m = @import("maint.zig");
const cmd = @import("cmd_maint.zig");
const refs = @import("refs.zig");
const Id = @import("object.zig").Oid;
const Graph = m.Graph;
const Str = []const u8;
const eq = m.eq;
const starts = m.starts;
const Options = struct {
    before: u64 = 0,
    unreachable_date: u64 = 0,
    dry: bool = false,
    verbose: bool = false,
    rewrite: bool = false,
    delete: ?usize = null,
    limit: usize = std.math.maxInt(usize),
    format: Str = "",
};

fn lines(g: *Graph, data: Str) ![]Str {
    var result: std.ArrayList(Str) = .empty;
    var it = std.mem.tokenizeScalar(u8, data, '\n');
    while (it.next()) |line| try result.append(g.c.gpa, line);
    return result.items;
}
fn newId(g: *Graph, line: Str) !Id {
    const h = g.r.algo.hexLen();
    if (line.len < 2 * h + 2) return error.BadLog;
    return Id.parseHex(g.r.algo, line[h + 1 ..][0..h]);
}
fn show(g: *Graph, data: Str, label: Str, opt: Options) !void {
    const entries = try lines(g, data);
    for (0..@min(entries.len, opt.limit)) |i| {
        const line = entries[entries.len - i - 1];
        const id = try newId(g, line);
        const msg = if (std.mem.indexOfScalar(u8, line, '\t')) |tab| line[tab + 1 ..] else "";
        var buf: [64]u8 = undefined;
        const w = g.c.out;
        if (eq(opt.format, "%gs")) try w.print("{s}\n", .{msg}) else if (eq(opt.format, "%H")) try w.print("{x}\n", .{id.bytes()}) else if (eq(opt.format, "%gd: %gs") or eq(label, "stash") and opt.format.len == 0) try w.print("{s}@{{{d}}}: {s}\n", .{ label, i, msg }) else if (opt.format.len == 0) try w.print("{s} {s}@{{{d}}}: {s}\n", .{ refs.abbrev(g.r, id, 7, &buf), label, i, msg }) else return error.BadFormat;
    }
}
pub fn stashList(g: *Graph, limit: usize) !void {
    try show(g, (try g.read("logs/refs/stash")) orelse "", "stash", .{ .limit = limit });
}
pub fn drop(g: *Graph, at: usize, expected: Id) !void {
    const data = (try g.read("logs/refs/stash")) orelse return error.NoStash;
    const entries = try lines(g, data);
    if (at >= entries.len or !(try newId(g, entries[entries.len - 1 - at])).eql(expected)) return error.StashChanged;
    var out: std.Io.Writer.Allocating = .init(g.c.gpa);
    var tip = Id{ .algo = g.r.algo };
    for (entries, 0..) |line, i| {
        if (i + at + 1 == entries.len) continue;
        try out.writer.print("{x}{s}\n", .{ tip.bytes(), line[g.r.algo.hexLen()..] });
        tip = try newId(g, line);
    }
    var tx = try @import("cmd_refs.zig").transaction(g.c, g.r, "", true);
    defer tx.deinit();
    tx.replace_log = .{ .dest = "refs/stash", .data = out.written(), .previous = data };
    try tx.prepare(&.{.{ .name = "refs/stash", .new = tip, .old = try newId(g, entries[entries.len - 1]) }});
    try tx.commitAtomic();
}
fn edit(g: *Graph, path: Str, opt: Options) !void {
    var l = try cmd.lock(g, path);
    defer l.deinit(g.c.io);
    const data = (try g.read(path)) orelse return;
    const entries = try lines(g, data);
    var out: std.Io.Writer.Allocating = .init(g.c.gpa);
    var tip = Id{ .algo = g.r.algo };
    for (entries, 0..) |line, i| {
        const id = try newId(g, line);
        const old = try Id.parseHex(g.r.algo, line[0..g.r.algo.hexLen()]);
        var fields = std.mem.tokenizeScalar(u8, std.mem.sliceTo(line, '\t'), ' ');
        var last: Str = "";
        var stamp: Str = "";
        while (fields.next()) |field| {
            stamp = last;
            last = field;
        }
        const when = try std.fmt.parseInt(u64, stamp, 10);
        const remove = if (opt.delete) |at| entries.len - i - 1 == at else when < opt.before or (when < opt.unreachable_date and (!reachable(g, old) or !reachable(g, id)));
        if (opt.verbose) {
            const msg = if (std.mem.indexOfScalar(u8, line, '\t')) |tab| line[tab + 1 ..] else "";
            try g.c.out.print("{s} {s}\n", .{ if (!remove) "keep" else if (opt.dry) "would prune" else "prune", msg });
        }
        if (remove) continue;
        if (opt.rewrite) try out.writer.print("{x}{s}\n", .{ tip.bytes(), line[g.r.algo.hexLen()..] }) else try out.writer.print("{s}\n", .{line});
        tip = id;
    }
    if (!opt.dry and !eq(out.written(), data)) try l.commit(g.c.io, out.written());
}
fn reachable(g: *Graph, id: Id) bool {
    return std.mem.allEqual(u8, id.bytes(), 0) or (g.nodes.get(id) orelse return false).live;
}
pub fn run(g: *Graph, args: []const [:0]const u8) !void {
    const action: Str = if (args.len == 0) "show" else args[0];
    const exists = eq(action, "exists");
    const deleting = eq(action, "delete");
    const expiring = eq(action, "expire");
    var all = false;
    var single = false;
    var explicit = false;
    var opt: Options = .{};
    if (expiring) {
        const cfg = try refs.readConfig(g.r);
        opt.before = try cmd.expire(g.c, cfg.get("gc", "reflogexpire") orelse "90.days.ago");
        opt.unreachable_date = try cmd.expire(g.c, cfg.get("gc", "reflogexpireunreachable") orelse "30.days.ago");
    }
    var name: Str = "HEAD";
    var has_name = false;
    for (args[@intFromBool(exists or deleting or expiring or eq(action, "show") and args.len != 0)..]) |arg| {
        if (starts(arg, "--expire")) explicit = true;
        if (eq(arg, "--single-worktree")) single = true else if (eq(arg, "--verbose")) opt.verbose = true else if (eq(arg, "--all")) all = true else if (eq(arg, "--rewrite")) opt.rewrite = true else if (eq(arg, "--dry-run") or eq(arg, "-n")) opt.dry = true else if (starts(arg, "--expire=")) opt.before = try cmd.expire(g.c, arg[9..]) else if (starts(arg, "--expire-unreachable=")) opt.unreachable_date = try cmd.expire(g.c, arg[21..]) else if (starts(arg, "--format=")) opt.format = arg[9..] else if (starts(arg, "-")) opt.limit = try std.fmt.parseInt(usize, arg[1..], 10) else {
            if (has_name) return error.TooManyArguments;
            name = arg;
            has_name = true;
        }
    }
    if (deleting) {
        const at = std.mem.lastIndexOf(u8, name, "@{") orelse return error.BadSelector;
        if (!std.mem.endsWith(u8, name, "}")) return error.BadSelector;
        opt.delete = try std.fmt.parseInt(usize, name[at + 2 .. name.len - 1], 10);
        name = name[0..at];
    }
    if (exists and args.len != 2) g.c.usage("git reflog exists <ref>");
    if (expiring and !all and !has_name) return;
    if (!refs.safe(name)) return error.BadRef;
    if (exists) {
        if (try g.read(g.fmt("logs/{s}", .{name})) == null) g.c.exit(1);
        return;
    }
    var s: refs.Store = .{ .repo = g.r };
    const full = if (eq(name, "HEAD") or starts(name, "refs/")) name else (s.lookup(name) orelse {
        try g.c.err.print("error: {s} points nowhere!\n", .{name});
        g.c.exit(255);
    }).name;
    const path = g.fmt("logs/{s}", .{full});
    if (!expiring and !deleting) return show(g, (try g.read(path)) orelse "", name, opt);
    if (expiring and opt.unreachable_date > opt.before) {
        try g.roots(false);
        try g.walk();
    }
    if (all and expiring) {
        var scan: Graph = .{ .r = g.r, .c = g.c };
        try scan.roots(true);
        for (scan.logs.items) |p| {
            if (single and starts(p, "worktrees/")) continue;
            if (!explicit and eq(p, "logs/refs/stash")) continue;
            try edit(g, p, opt);
        }
    } else try edit(g, path, opt);
}
