const std = @import("std");
const patch = @import("patch.zig");
const Str = []const u8;
const eq = patch.eq;
const chomp = patch.chomp;
const Line = patch.Line;
const Ctx = @import("main.zig").Ctx;
const mem = std.mem;
pub const Whitespace = enum { nowarn, warn, fix, @"error", all };
const Rules = struct {
    trailing: bool = true,
    blank: bool = true,
    space: bool = true,
    indent: bool = false,
    tab: bool = false,
    cr: bool = false,
    width: usize = 8,
    fn parse(text: Str) Rules {
        var r: Rules = .{};
        var iter = mem.tokenizeAny(u8, text, ", \t");
        while (iter.next()) |token| {
            const on = token[0] != '-';
            const name = if (on) token else token[1..];
            if (name.len == 0) continue;
            if (patch.starts("trailing-space", name)) {
                r.trailing = on;
                r.blank = on;
            } else if (patch.starts("blank-at-eol", name)) {
                r.trailing = on;
            } else if (patch.starts("blank-at-eof", name)) {
                r.blank = on;
            } else if (patch.starts("space-before-tab", name)) {
                r.space = on;
            } else if (patch.starts("indent-with-non-tab", name)) {
                r.indent = on;
            } else if (patch.starts("tab-in-indent", name)) {
                r.tab = on;
            } else if (patch.starts("cr-at-eol", name)) {
                r.cr = on;
            } else if (patch.starts(name, "tabwidth=")) {
                const n = std.fmt.parseInt(u8, name[9..], 10) catch continue;
                if (n != 0) r.width = n;
            }
        }
        return r;
    }
};
pub const Match = struct {
    rules: Rules = .{},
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
    pub fn configure(m: *Match, s: *@import("cmd_index.zig").State, path: Str) !void {
        const value = (try @import("attr.zig").lookup(s, path)).get("whitespace");
        m.rules = switch (value) {
            .unset => Rules.parse("-trailing,-space"),
            .set => Rules.parse("indent,cr"),
            .value => Rules.parse(value.value),
            .unspecified => Rules.parse(s.cfg.get("core", "whitespace") orelse ""),
        };
    }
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
            const r = m.rules;
            const end = if (r.cr and mem.endsWith(u8, text, "\r")) text.len - 1 else text.len;
            const trim = if (r.trailing) mem.trimEnd(u8, text[0..end], " \t\r") else text[0..end];
            const indent = trim[0 .. trim.len - mem.trimStart(u8, trim, " \t").len];
            const bad = r.space and mem.indexOf(u8, indent, " \t") != null;
            const tabs = r.tab and mem.indexOfScalar(u8, indent, '\t') != null;
            var wide = false;
            var runs = mem.tokenizeScalar(u8, indent, '\t');
            while (runs.next()) |run| {
                if (run.len >= r.width and r.indent) wide = true;
            }
            if (!bad and !tabs and !wide and trim.len == end) continue;
            const warning = if (bad and trim.len != end) "trailing whitespace, space before tab in indent" else if (bad) "space before tab in indent" else if (wide) "indent with spaces" else if (tabs) "tab in indent" else "trailing whitespace";
            try m.warn(f.source, l.*, warning, text);
            if (m.ws == .fix) {
                var out: std.ArrayList(u8) = .empty;
                var spaces: usize = 0;
                for (indent) |c| {
                    if (c == ' ') {
                        spaces += 1;
                        continue;
                    }
                    if (tabs) try out.appendNTimes(m.c.gpa, ' ', (1 + spaces / r.width) * r.width) else if (bad or wide) try out.appendNTimes(m.c.gpa, '\t', 1 + spaces / r.width) else {
                        try out.appendNTimes(m.c.gpa, ' ', spaces);
                        try out.append(m.c.gpa, '\t');
                    }
                    spaces = 0;
                }
                if (wide) {
                    try out.appendNTimes(m.c.gpa, '\t', spaces / r.width);
                    spaces %= r.width;
                }
                try out.appendSlice(m.c.gpa, trim[indent.len - spaces ..]);
                try out.appendSlice(m.c.gpa, l.data[end..]);
                l.data = out.items;
                m.fixed += 1;
            }
        };
    }
    fn same(m: Match, x: Str, y: Str) bool {
        if (eq(x, y)) return true;
        if (m.inaccurate and eq(chomp(x), chomp(y))) return true;
        if (m.ws == .fix and eq(mem.trimEnd(u8, x, " \t\n\r"), mem.trimEnd(u8, y, " \t\n\r"))) return true;
        if (m.ws == .fix and (m.rules.tab or m.rules.indent)) {
            const l = mem.trimStart(u8, x, " \t");
            const r = mem.trimStart(u8, y, " \t");
            if (eq(l, r) and columns(x[0 .. x.len - l.len], m.rules.width) == columns(y[0 .. y.len - r.len], m.rules.width)) return true;
        }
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
                    if (m.rules.blank and m.ws != .nowarn and i == result.items.len and lines.len != 0) {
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
                if (leading == h.lines.len or (leading - left <= m.min and trailing - right <= m.min)) {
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
        if (m.inaccurate and !mem.endsWith(u8, data, "\n") and result.items.len != 0) {
            const last = &result.items[result.items.len - 1];
            last.* = chomp(last.*);
        }
        return try mem.join(m.c.gpa, "", result.items);
    }
};
pub fn plural(n: usize) Str {
    return if (n == 1) "" else "s";
}
fn columns(indent: Str, width: usize) usize {
    var n: usize = 0;
    for (indent) |c| n += if (c == ' ') 1 else width - n % width;
    return n;
}
