//! Group log records by identity. The same grouping code handles piped
//! medium/raw logs, which do not require an open repository.
const std = @import("std");
const mem = std.mem;
const hist = @import("history.zig");
const eq = hist.eq;
const starts = hist.starts;
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const Group = struct {
    name: Str,
    titles: std.ArrayList(Str) = .empty,
    fn less(numbered: bool, a: Group, b: Group) bool {
        if (numbered and a.titles.items.len != b.titles.items.len) return a.titles.items.len > b.titles.items.len;
        return mem.lessThan(u8, a.name, b.name);
    }
};
const Groups = struct {
    a: mem.Allocator,
    items: std.ArrayList(Group) = .empty,
    email: bool = false,
    mailmap: @import("sign_mailmap.zig").Map = .{},
    fn add(g: *Groups, ident: Str, title: Str) !void {
        const end = mem.indexOfScalar(u8, ident, '>') orelse return;
        const who = g.mailmap.apply(@import("log.zig").identity(ident[0 .. end + 1]) catch return);
        const name = if (g.email) try std.fmt.allocPrint(g.a, "{s} <{s}>", .{ who.name, who.email }) else who.name;
        const group = for (g.items.items) |*item| {
            if (eq(item.name, name)) break item;
        } else blk: {
            try g.items.append(g.a, .{ .name = name });
            break :blk &g.items.items[g.items.items.len - 1];
        };
        var text = mem.trim(u8, title, " \t\n");
        if (starts(text, "[PATCH")) if (mem.indexOfScalar(u8, text, ']')) |i| {
            text = mem.trimStart(u8, text[i + 1 ..], " ");
        };
        try group.titles.append(g.a, if (text.len == 0) "<none>" else text);
    }
    fn read(g: *Groups, text: Str, committer: bool) !void {
        var lines = mem.splitScalar(u8, text, '\n');
        var name: ?Str = null;
        var body = false;
        while (lines.next()) |line| {
            const key = if (committer) "committer " else "Author: ";
            if (starts(line, key) or (!committer and starts(line, "author ")) or (committer and starts(line, "Commit: "))) {
                name = mem.trimStart(u8, line[(mem.indexOfScalar(u8, line, ' ') orelse continue) + 1 ..], " ");
                body = false;
            } else if (line.len == 0) {
                body = true;
            } else if (body and name != null) {
                try g.add(name.?, line);
                name = null;
            }
        }
    }
};

pub fn run(ctx: *Ctx, args: []const [:0]const u8) !void {
    var groups = Groups{ .a = ctx.gpa, .mailmap = try @import("sign_mailmap.zig").Map.discover(ctx) };
    var summary = false;
    var numbered = false;
    var committer = false;
    var revisions = false;
    var flags: std.ArrayList([:0]const u8) = .empty;
    var format: Str = "%s";
    for (args) |v| {
        if (eq(v, "--summary")) {
            summary = true;
            continue;
        }
        if (eq(v, "--numbered")) {
            numbered = true;
            continue;
        }
        if (eq(v, "--email")) {
            groups.email = true;
            continue;
        }
        if (eq(v, "--committer") or eq(v, "--group=committer")) {
            committer = true;
            continue;
        }
        if (eq(v, "--group=author")) continue;
        if (starts(v, "--group=")) ctx.die("unknown group type: {s}", .{v[8..]});
        if (starts(v, "--format=")) {
            format = v[9..];
            continue;
        }
        if (v.len > 1 and v[0] == '-' and mem.indexOfNone(u8, v[1..], "snec") == null) {
            for (v[1..]) |ch| switch (ch) {
                's' => summary = true,
                'n' => numbered = true,
                'c' => committer = true,
                'e' => groups.email = true,
                else => unreachable,
            };
            continue;
        }
        if (!starts(v, "-") or hist.Set.selector(v)) revisions = true;
        try flags.append(ctx.gpa, v);
    }
    if (revisions) {
        const fmt = try std.fmt.allocPrintSentinel(ctx.gpa, "--format={s}%x00{s}%x00", .{ if (committer) @as(Str, "%cn <%ce>") else "%an <%ae>", format }, 0);
        try flags.insert(ctx.gpa, 0, fmt);
        var out: std.Io.Writer.Allocating = .init(ctx.gpa);
        var sub = ctx.*;
        sub.out = &out.writer;
        @import("cmd_log.zig").run(&sub, flags.items, false);
        var parts = mem.splitScalar(u8, out.written(), 0);
        while (parts.next()) |name| {
            const title = parts.next() orelse break;
            try groups.add(mem.trimStart(u8, name, "\n"), title);
        }
    } else try groups.read(ctx.readStdin(), committer);
    mem.sort(Group, groups.items.items, numbered, Group.less);
    for (groups.items.items) |g| {
        const count = g.titles.items.len;
        if (summary) {
            try ctx.out.print("{d:>6}\t{s}\n", .{ count, g.name });
        } else {
            try ctx.out.print("{s} ({d}):\n", .{ g.name, count });
            var it = mem.reverseIterator(g.titles.items);
            while (it.next()) |title| try ctx.out.print("      {s}\n", .{title});
            try ctx.out.writeByte('\n');
        }
    }
}
