//! Grep's byte-oriented BRE/ERE matcher. Use the existing Zig ERE
//! bytecode compiler, but retain the start offset of each active thread
//! for POSIX leftmost-longest matching, -w, columns, and repeated -o.
const std = @import("std");
const ERE = @import("config_regex.zig").Regex;
const Str = []const u8;
const Allocator = std.mem.Allocator;
pub const Mode = enum { basic, extended, fixed, perl };
pub const Range = struct {
    start: usize,
    end: usize,
    pub fn first(x: ?Range, y: ?Range) ?Range {
        const a = x orelse return y;
        const b = y orelse return a;
        return if (a.start < b.start or (a.start == b.start and a.end >= b.end)) a else b;
    }
};
fn word(c: u8) bool {
    return c == '_' or std.ascii.isAlphanumeric(c);
}
fn translate(a: Allocator, p: Str, mode: Mode) !Str {
    var buf: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var bracket = false;
    while (i < p.len) : (i += 1) {
        const ch = p[i];
        if (bracket) {
            try buf.append(a, ch);
            if (ch == ']') bracket = false;
            continue;
        }
        if (ch == '[') {
            bracket = true;
            try buf.append(a, ch);
            continue;
        }
        const escaped = ch == '\\';
        if (escaped) {
            i += 1;
            if (i == p.len) return error.InvalidPattern;
        }
        const c = p[i];
        if (escaped) {
            const expansion: ?Str = switch (c) {
                'w' => "[[:alnum:]_]",
                'W' => "[^[:alnum:]_]",
                's' => "[[:space:]]",
                'S' => "[^[:space:]]",
                'd' => if (mode == .perl) "[[:digit:]]" else null,
                'D' => if (mode == .perl) "[^[:digit:]]" else null,
                else => null,
            };
            if (expansion) |e| {
                try buf.appendSlice(a, e);
                continue;
            }
            if (mode == .perl and c == 'x' and i + 3 < p.len and p[i + 1] == '{') {
                const end = std.mem.indexOfScalarPos(u8, p, i + 2, '}') orelse return error.InvalidPattern;
                const byte = std.fmt.parseInt(u8, p[i + 2 .. end], 16) catch return error.InvalidPattern;
                try buf.appendSlice(a, &.{ '\\', byte });
                i = end;
                continue;
            }
        }
        const special = mode == .basic and std.mem.indexOfScalar(u8, "()+?|{}", c) != null;
        if (escaped != special or (!escaped and mode == .basic and ((c == '*' and i == 0) or (c == '^' and i > 0 and p[i - 1] != '(' and p[i - 1] != '|') or (c == '$' and i + 1 < p.len and !std.mem.startsWith(u8, p[i + 1 ..], "\\)") and !std.mem.startsWith(u8, p[i + 1 ..], "\\|"))))) try buf.append(a, '\\');
        try buf.append(a, c);
    }
    return buf.items;
}
const Thread = struct { pc: usize, start: usize };
pub const Regex = struct {
    literal: ?Str = null,
    program: ?ERE = null,
    fold: bool,
    whole: bool,
    boundary_start: bool = false,
    boundary_end: bool = false,
    active: []Thread = &.{},
    pending: []Thread = &.{},
    pub fn compile(a: Allocator, pattern: Str, mode: Mode, fold: bool, whole: bool) !Regex {
        var r = Regex{ .fold = fold, .whole = whole };
        var p = pattern;
        if (mode != .fixed) {
            if (std.mem.startsWith(u8, p, "\\<") or std.mem.startsWith(u8, p, "\\b")) {
                r.boundary_start = true;
                p = p[2..];
            }
            if (std.mem.endsWith(u8, p, "\\>") or std.mem.endsWith(u8, p, "\\b")) {
                r.boundary_end = true;
                p = p[0 .. p.len - 2];
            }
        }
        if (mode == .fixed or std.mem.indexOfAny(u8, p, ".[]^$*+?{}()|\\") == null) {
            r.literal = p;
            return r;
        }
        const code = try ERE.compile(a, try translate(a, p, mode));
        r.program = code;
        r.active = try a.alloc(Thread, code.code.len);
        r.pending = try a.alloc(Thread, code.code.len);
        return r;
    }
    fn startOK(r: Regex, s: Str, i: usize) bool {
        return (!r.whole and !r.boundary_start) or i == 0 or !word(s[i - 1]);
    }
    fn endOK(r: Regex, s: Str, i: usize, j: usize) bool {
        return (!r.whole or i < j) and ((!r.whole and !r.boundary_end) or j == s.len or !word(s[j]));
    }
    fn push(r: Regex, n: *usize, pc: usize, start: usize) void {
        const seen = r.program.?.seen;
        if (seen[pc]) return;
        seen[pc] = true;
        r.active[n.*] = .{ .pc = pc, .start = start };
        n.* += 1;
    }
    pub fn find(r: Regex, s: Str, offset: usize) ?Range {
        if (r.literal) |p| {
            var i = offset;
            while (i + p.len <= s.len) : (i += 1) {
                if (!r.startOK(s, i)) continue;
                if (!(if (r.fold) std.ascii.eqlIgnoreCase(p, s[i..][0..p.len]) else std.mem.eql(u8, p, s[i..][0..p.len]))) continue;
                if (r.endOK(s, i, i + p.len)) return .{ .start = i, .end = i + p.len };
            }
            return null;
        }
        const re = r.program.?;
        @memset(re.seen, false);
        var result: ?Range = null;
        var next: usize = 0;
        for (offset..s.len + 1) |pos| {
            var n: usize = 0;
            var used: usize = 0;
            // Complete each earlier start's epsilon closure before seeding a
            // later start. Two threads at the same pc have identical futures.
            for (0..next + 1) |k| {
                if (k == next) {
                    if (result != null or !r.startOK(s, pos)) break;
                    r.push(&n, 0, pos);
                } else {
                    const t = r.pending[k];
                    r.push(&n, t.pc, t.start);
                }
                while (used < n) : (used += 1) {
                    const t = r.active[used];
                    const op = re.code[t.pc];
                    switch (op.kind) {
                        .accept => if (r.endOK(s, t.start, pos)) {
                            result = Range.first(result, .{ .start = t.start, .end = pos });
                        },
                        .jump => r.push(&n, op.next, t.start),
                        .split => {
                            r.push(&n, op.next, t.start);
                            r.push(&n, op.alt, t.start);
                        },
                        .bol => if (pos == 0) r.push(&n, op.next, t.start),
                        .eol => if (pos == s.len) r.push(&n, op.next, t.start),
                        .byte => {},
                    }
                }
            }
            next = 0;
            for (r.active[0..n]) |t| {
                re.seen[t.pc] = false;
                const op = re.code[t.pc];
                if (op.kind != .byte or pos == s.len or (result != null and result.?.start < t.start)) continue;
                const c = s[pos];
                if (op.bytes.isSet(c) or (r.fold and std.ascii.isAlphabetic(c) and op.bytes.isSet(c ^ 32))) {
                    r.pending[next] = .{ .pc = op.next, .start = t.start };
                    next += 1;
                }
            }
            if (next == 0 and result != null) break;
        }
        return result;
    }
};
test "leftmost longest and BRE repetitions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const re = try Regex.compile(a, "(a|ab)+", .extended, false, false);
    try std.testing.expectEqual(Range{ .start = 1, .end = 5 }, re.find("xabab", 0).?);
    const basic = try Regex.compile(a, "[[:digit:]]\\{2,3\\}", .basic, false, true);
    try std.testing.expectEqual(Range{ .start = 5, .end = 8 }, basic.find("x12  123", 0).?);
}
