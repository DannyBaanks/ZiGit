const std = @import("std");
const patch = @import("patch.zig");
const Str = []const u8;
const eq = patch.eq;
const chomp = patch.chomp;
const Line = patch.Line;
const Ctx = @import("main.zig").Ctx;
const mem = std.mem;
pub const Whitespace = enum { nowarn, warn, fix, @"error", all };
pub const Match = struct {
    c: *Ctx,
    min: usize = std.math.maxInt(usize),
    zero: bool = false,
    ignore: bool = false,
    no_add: bool = false,
    inaccurate: bool = false,
    verbose: bool = false,
    quiet: bool = false,
    reject: bool = false,
    ws: Whitespace = .warn,
    errors: usize = 0,
    fixed: usize = 0,
    pub fn msg(m: *Match, comptime fmt: Str, args: anytype) !void {
        if (!m.quiet) try m.c.err.print(fmt, args);
    }
    pub fn stop(m: Match) bool {
        return m.errors != 0 and (m.ws == .@"error" or m.ws == .all);
    }
    pub fn summary(m: *Match) !void {
        if (m.errors == 0) return;
        const n = if (m.ws == .fix) m.fixed else m.errors;
        if (m.errors > 5 and m.ws != .all) try m.msg("warning: squelched {d} whitespace error{s}\n", .{ m.errors - 5, plural(m.errors - 5) });
        if (m.ws == .fix) {
            if (n != 0) try m.msg("warning: {d} line{s} applied after fixing whitespace errors.\n", .{ n, plural(n) });
        } else try m.msg("{s}: {d} line{s} add{s} whitespace errors.\n", .{ if (m.stop()) "error" else "warning", n, plural(n), if (n == 1) "s" else "" });
    }
    fn warn(m: *Match, source: Str, ln: Line, what: Str, text: Str) !void {
        m.errors += 1;
        if (m.errors <= 5 or m.ws == .all) try m.msg("{s}:{d}: {s}.\n{s}\n", .{ source, ln.number, what, text });
    }
    pub fn whitespace(m: *Match, f: patch.File) !void {
        if (m.ws == .nowarn) return;
        for (f.hunks.items) |h| for (h.lines) |*l| {
            if (l.kind != '+') continue;
            const text = chomp(l.data);
            const trim = mem.trimEnd(u8, text, " \t\r");
            const indent = trim[0 .. trim.len - mem.trimStart(u8, trim, " \t").len];
            const bad = mem.indexOf(u8, indent, " \t") != null;
            if (!bad and trim.len == text.len) continue;
            try m.warn(f.source, l.*, if (bad and trim.len != text.len) "trailing whitespace, space before tab in indent" else if (bad) "space before tab in indent" else "trailing whitespace", text);
            if (m.ws == .fix) {
                var out: std.ArrayList(u8) = .empty;
                var spaces: usize = 0;
                for (indent) |c| {
                    if (c == ' ') {
                        spaces += 1;
                        continue;
                    }
                    try out.appendNTimes(m.c.gpa, '\t', 1 + spaces / 8);
                    spaces = 0;
                }
                try out.appendSlice(m.c.gpa, trim[indent.len - spaces ..]);
                try out.appendSlice(m.c.gpa, l.data[text.len..]);
                l.data = out.items;
                m.fixed += 1;
            }
        };
    }
    fn same(m: Match, x: Str, y: Str) bool {
        if (eq(x, y)) return true;
        if (m.inaccurate and eq(chomp(x), chomp(y))) return true;
        if (m.ws == .fix and eq(mem.trimEnd(u8, x, " \t\n\r"), mem.trimEnd(u8, y, " \t\n\r"))) return true;
        if (!m.ignore) return false;
        var a = mem.trimEnd(u8, x, "\r\n");
        var b = mem.trimEnd(u8, y, "\r\n");
        while (a.len != 0 and b.len != 0) {
            if (std.ascii.isWhitespace(a[0]) and std.ascii.isWhitespace(b[0])) {
                a = mem.trimStart(u8, a, " \t\r\n\x0b\x0c");
                b = mem.trimStart(u8, b, " \t\r\n\x0b\x0c");
            } else if (a[0] == b[0]) {
                a = a[1..];
                b = b[1..];
            } else return false;
        }
        return a.len == b.len;
    }
    fn matches(m: Match, hay: []const Str, lines: []const Line) bool {
        var i: usize = 0;
        for (lines) |l| {
            if (l.kind == '+') continue;
            if (!m.same(hay[i], l.data)) return false;
            i += 1;
        }
        return true;
    }
    fn locate(m: Match, hay: []const Str, lines: []const Line, size: usize, want: usize, head: bool, tail: bool) ?usize {
        if (size > hay.len) return null;
        const last = hay.len - size;
        if (head and tail and last != 0) return null;
        if (head or tail) {
            const pos = if (head) 0 else last;
            return if (m.matches(hay[pos..], lines)) pos else null;
        }
        const at = @min(want, last);
        for (0..@max(at, last - at) + 1) |d| {
            if (at + d <= last and m.matches(hay[at + d ..], lines)) return at + d;
            if (d != 0 and at >= d and m.matches(hay[at - d ..], lines)) return at - d;
        }
        return null;
    }
    pub fn apply(m: *Match, f: patch.File, data: Str) !?Str {
        var result: std.ArrayList(Str) = .empty;
        try result.appendSlice(m.c.gpa, try patch.split(m.c.gpa, data));
        for (f.hunks.items, 1..) |*h, n| {
            var leading: usize = 0;
            var trailing: usize = 0;
            var count: usize = 0;
            for (h.lines) |l| {
                if (l.kind != '+') count += 1;
            }
            while (leading < h.lines.len and h.lines[leading].kind == ' ') leading += 1;
            while (trailing < h.lines.len and h.lines[h.lines.len - trailing - 1].kind == ' ') trailing += 1;
            var head = h.old == 0 or (!m.zero and h.old == 1);
            var tail = !m.zero and trailing == 0;
            var left: usize = 0;
            var right: usize = 0;
            const want = h.new -| 1;
            while (true) {
                const lines = h.lines[left .. h.lines.len - right];
                const size = count - left - right;
                if (m.locate(result.items, lines, size, want + left, head, tail)) |pos| {
                    if (left + right > 0) try m.msg("Context reduced to ({d}/{d}) to apply fragment at {d}\n", .{ leading - left, trailing - right, pos + 1 });
                    if (m.verbose and pos != want + left) {
                        const offset = @as(i64, @intCast(pos)) - @as(i64, @intCast(want + left));
                        try m.msg("Hunk #{d} succeeded at {d} (offset {d} line{s}).\n", .{ n, pos + 1, offset, plural(@abs(offset)) });
                    }
                    var replacement: std.ArrayList(Str) = .empty;
                    var i = pos;
                    for (lines) |l| {
                        switch (l.kind) {
                            ' ' => try replacement.append(m.c.gpa, result.items[i]),
                            '+' => if (!m.no_add) try replacement.append(m.c.gpa, l.data),
                            else => {},
                        }
                        if (l.kind != '+') i += 1;
                    }
                    if (m.ws != .nowarn and i == result.items.len and lines.len != 0) {
                        var j = lines.len;
                        while (j > 0 and lines[j - 1].kind == '+' and mem.trim(u8, lines[j - 1].data, " \t\r\n").len == 0) j -= 1;
                        if (j < lines.len) {
                            try m.warn(f.source, lines[j], "new blank line at EOF", "+");
                            if (m.ws == .fix) replacement.items.len -|= lines.len - j;
                        }
                    }
                    try result.replaceRange(m.c.gpa, pos, size, replacement.items);
                    break;
                }
                if (leading - left <= m.min and trailing - right <= m.min) {
                    if (m.verbose) {
                        try m.msg("error: while searching for:\n", .{});
                        for (h.lines) |l| if (l.kind != '+') try m.msg("{s}", .{l.data});
                        try m.msg("\n", .{});
                    }
                    try m.msg("error: patch failed: {s}:{d}\n", .{ f.old, h.old });
                    if (!m.reject) return null;
                    h.rejected = true;
                    break;
                }
                if (head or tail) {
                    head = false;
                    tail = false;
                    continue;
                }
                const a = leading - left;
                const b = trailing - right;
                if (a >= b) left += 1;
                if (b >= a) right += 1;
            }
        }
        return try mem.join(m.c.gpa, "", result.items);
    }
};
pub fn plural(n: usize) Str {
    return if (n == 1) "" else "s";
}
