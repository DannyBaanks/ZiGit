const std = @import("std");
const mem = std.mem;
const Str = []const u8;
const Args = []const [:0]const u8;
const Ctx = @import("main.zig").Ctx;
const refs = @import("refs.zig");
const log = @import("log.zig");
const fmt = std.fmt.allocPrint;
const eq = @import("history.zig").eq;
fn number(s: Str) !usize {
    return try std.fmt.parseInt(u31, s, 10);
}
fn width(s: Str) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}
pub fn column(c: *Ctx, args: Args) !void {
    var mode: Str = "never";
    var indent: Str = "";
    var nl: Str = "\n";
    var limit = number(c.env.get("COLUMNS") orelse "80") catch 80;
    var padding: usize = 1;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const option = mem.sliceTo(args[i], '=');
        const value = if (option.len < args[i].len) args[i][option.len + 1 ..] else blk: {
            i += 1;
            if (i == args.len) c.usage("git column [<options>]");
            break :blk args[i];
        };
        if (eq(option, "--mode")) mode = value else if (eq(option, "--indent")) indent = value else if (eq(option, "--nl")) nl = value else if (eq(option, "--padding")) padding = try number(value) else if (eq(option, "--width")) limit = try number(value) else if (eq(option, "--command")) {
            const cfg = try @import("cmd_config.zig").read(c, null);
            mode = cfg.get("column", value) orelse cfg.get("column", "ui") orelse mode;
        } else c.usage("git column [<options>]");
    }
    var dense = false;
    var row = false;
    var plain = false;
    var enabled = true;
    var tokens = mem.tokenizeAny(u8, mode, ", ");
    while (tokens.next()) |v| {
        if (eq(v, "never") or eq(v, "auto")) enabled = false else if (eq(v, "always")) enabled = true else if (eq(v, "dense")) dense = true else if (eq(v, "nodense")) dense = false else if (eq(v, "plain")) plain = true else if (eq(v, "row")) row = true else if (!eq(v, "column")) c.die("unsupported option '{s}'", .{v});
    }
    const data = c.readStdin();
    const w = c.out;
    if (!enabled) return w.writeAll(data);
    var lines: std.ArrayList(Str) = .empty;
    var longest: usize = 0;
    var it = mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (it.index == null and line.len == 0) break;
        longest = @max(longest, width(line));
        try lines.append(c.gpa, line);
    }
    const n = lines.items.len;
    if (n == 0) return;
    const available = limit -| width(indent);
    var columns = if (plain) @as(usize, 1) else @max(1, @min(n, available / @max(1, longest + padding)));
    var rows = (n + columns - 1) / columns;
    const widths = try c.gpa.alloc(usize, n);
    @memset(widths, longest);
    if (dense and !plain) {
        while (true) {
            columns = (n + rows - 1) / rows;
            @memset(widths[0..columns], 0);
            for (lines.items, 0..) |line, k| {
                const col = if (row) k % columns else k / rows;
                widths[col] = @max(widths[col], width(line));
            }
            var total: usize = 0;
            for (widths[0..columns]) |size| total += size + padding;
            if (total > available and columns > 1) {
                rows += 1;
                break;
            }
            if (rows == 1) break;
            rows -= 1;
        }
        columns = (n + rows - 1) / rows;
        @memset(widths[0..columns], 0);
        for (lines.items, 0..) |line, k| {
            const col = if (row) k % columns else k / rows;
            widths[col] = @max(widths[col], width(line));
        }
    }
    for (0..rows) |y| {
        try w.writeAll(indent);
        for (0..columns) |x| {
            const k = if (row) y * columns + x else x * rows + y;
            if (k >= n) break;
            const line = lines.items[k];
            try w.writeAll(line);
            if (x + 1 < columns and k + (if (row) @as(usize, 1) else rows) < n) try w.splatByteAll(' ', widths[x] - width(line) + padding);
        }
        try w.writeAll(nl);
    }
}
fn describe(c: *Ctx, rec: log.Record) !void {
    try c.out.print("  {s} ({s})\n\n", .{ (try log.Message.parse(c.gpa, rec.message)).subject, try @import("log_date.zig").format(c, rec.committer.date, .iso) });
}
pub fn request(c: *Ctx, args: Args) !void {
    var patch = false;
    var i: usize = 0;
    if (i < args.len and eq(args[i], "-p")) {
        patch = true;
        i += 1;
    }
    if (i < args.len and eq(args[i], "--")) i += 1;
    const pos = args[i..];
    if (pos.len < 2 or pos.len > 3) c.usage("git request-pull [-p] <start> <url> [<end>]");
    var r = c.openRepo();
    var store = refs.Store{ .repo = &r };
    const cfg = try @import("cmd_config.zig").read(c, &r);
    const url = cfg.get(try fmt(c.gpa, "remote.{s}", .{pos[1]}), "url") orelse pos[1];
    const end: Str = if (pos.len == 3) pos[2] else "HEAD";
    const local = mem.sliceTo(end, ':');
    const target = if (end.len > local.len) end[local.len + 1 ..] else local;
    const start = refs.resolve(&r, pos[0], null) catch c.die("Not a valid revision: {s}", .{pos[0]});
    const tip = refs.resolve(&r, local, null) catch c.die("Not a valid revision: {s}", .{local});
    const id = try refs.peel(&r, tip, .commit);
    const roots = try @import("merge_base.zig").bases(&r, &.{ try refs.peel(&r, start, .commit), id }, .normal);
    if (roots.len == 0) c.die("No commits in common between {s} and {s}", .{ pos[0], local });
    const base = roots[0];
    const hex = @import("transport.zig").hex;
    const hash = hex(c, id);
    var out: std.Io.Writer.Allocating = .init(c.gpa);
    var sub = c.*;
    sub.out = &out.writer;
    @import("cmd_transport.zig").run(&sub, "ls-remote", &.{ "--", pos[1] });
    var lines = mem.tokenizeScalar(u8, out.written(), '\n');
    var found = false;
    var matches = false;
    var branch: Str = if (pos.len == 3) target else "";
    while (lines.next()) |line| {
        const sep = mem.indexOfScalar(u8, line, '\t') orelse continue;
        const name = mem.sliceTo(line[sep + 1 ..], '^');
        if (!eq(name, target) and !(name.len > target.len and name[name.len - target.len - 1] == '/' and mem.endsWith(u8, name, target))) continue;
        const object = line[0..sep];
        if (eq(object, hash)) found = true;
        if (eq(object, hex(c, tip)) and !mem.endsWith(u8, line, "^{}")) matches = true;
        if (pos.len == 3) branch = if (mem.startsWith(u8, name, "refs/heads/")) name[11..] else if (mem.startsWith(u8, name, "refs/")) name[5..] else name;
    }
    if (!found or !matches) {
        if (!found) try c.err.print("warn: No match for commit {s} found at {s}\n", .{ hash, url }) else try c.err.print("warn: {s} found at {s} but points to a different object\n", .{ if (store.lookup(local)) |ref| ref.name else local, url });
        try c.err.print("warn: Are you sure you pushed '{s}' there?\n", .{target});
    }
    const w = c.out;
    try w.print("The following changes since commit {s}:\n\n", .{hex(c, base)});
    try describe(c, try log.Record.read(&r, base));
    try w.print("are available in the Git repository at:\n\n  {s} {s}\n\nfor you to fetch changes up to {s}:\n\n", .{ url, branch, hash });
    try describe(c, try log.Record.read(&r, id));
    const rule = "-" ** 64 ++ "\n";
    try w.writeAll(rule);
    if (!tip.eql(id)) {
        const body = @import("history_tag.zig").body((try r.readObject(&tip)).data);
        const text = body[0 .. mem.indexOf(u8, body, "-----BEGIN ") orelse body.len];
        try w.print("{s}\n\n" ++ rule, .{mem.trimEnd(u8, text, "\n")});
    }
    const range = try std.fmt.allocPrintSentinel(c.gpa, "{s}..{s}", .{ hex(c, base), hash }, 0);
    try @import("history_short.zig").run(c, &.{range});
    @import("cmd_diff.zig").run(c, "diff", if (patch) &.{ "--stat", "--summary", "-p", range } else &.{ "--stat", "--summary", range });
    if (!found or !matches) c.exit(1);
}
