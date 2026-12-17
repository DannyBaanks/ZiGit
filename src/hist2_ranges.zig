//! Convert -L operands to one selection, retaining a separate regex search
//! cursor so out-of-order and overlapping ranges can be combined.
const std = @import("std");
const mem = std.mem;
const Regex = @import("config_regex.zig").Regex;
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const starts = @import("history.zig").starts;

fn header(line: Str) bool {
    return std.ascii.isAlphabetic(line[0]) or line[0] == '_' or line[0] == '$';
}
fn find(ctx: *Ctx, lines: []const Str, start: usize, pat: Str, func: bool) !usize {
    const re = try Regex.compile(ctx.gpa, pat);
    if (start < lines.len) for (lines[start..], start..) |line, i| {
        if ((!func or header(line)) and re.matches(mem.trimEnd(u8, line, "\n"))) return i + 1;
    };
    ctx.die("-L parameter '{s}' starting at line {d}: {s}", .{ pat, start +| 1, if (func) @as(Str, "no match") else "No match" });
}
fn number(ctx: *Ctx, raw: Str) !usize {
    const n = std.fmt.parseInt(usize, raw, 10) catch return error.Usage;
    if (n == 0) ctx.die("-L invalid line number: 0", .{});
    return n;
}
fn endpoint(ctx: *Ctx, lines: []const Str, cursor: usize, rest: *Str, default: usize) !usize {
    const x = rest.*;
    if (starts(x, "/")) {
        var i: usize = 1;
        while (i < x.len) : (i += 1) {
            if (x[i] == '/') {
                rest.* = x[i + 1 ..];
                return find(ctx, lines, cursor, x[1..i], false);
            }
            if (x[i] == '\\') i += 1;
        }
        return error.Usage;
    }
    const val = mem.sliceTo(x, ',');
    rest.* = x[val.len..];
    if (val.len == 0) return default;
    return number(ctx, val);
}

pub fn select(ctx: *Ctx, path: Str, lines: []const Str, ranges: []const Str) ![]bool {
    const keep = try ctx.gpa.alloc(bool, lines.len);
    @memset(keep, ranges.len == 0);
    var cursor: usize = 0;
    for (ranges) |raw| {
        var rest = raw;
        if (starts(rest, "^:") or starts(rest, "^/")) {
            rest = rest[1..];
            cursor = 0;
        }
        var lo: usize = 1;
        var hi: usize = lines.len;
        if (starts(rest, ":")) {
            lo = try find(ctx, lines, cursor, rest[1..], true);
            hi = lo;
            while (hi < lines.len and !header(lines[hi])) hi += 1;
        } else {
            lo = try endpoint(ctx, lines, cursor, &rest, 1);
            if (rest.len != 0) {
                if (rest[0] != ',') return error.Usage;
                rest = rest[1..];
                if (starts(rest, "+") or starts(rest, "-")) {
                    const count = std.fmt.parseInt(usize, rest[1..], 10) catch return error.Usage;
                    if (count == 0) ctx.die("-L invalid empty range", .{});
                    hi = if (rest[0] == '+') lo +| (count - 1) else @max(1, lo -| (count - 1));
                } else {
                    hi = try endpoint(ctx, lines, lo - 1, &rest, lines.len);
                    if (rest.len != 0) return error.Usage;
                }
                if (hi != 0 and hi < lo) mem.swap(usize, &lo, &hi);
            }
        }
        if (lo > lines.len) ctx.die("file {s} has only {d} line{s}", .{ path, lines.len, if (lines.len == 1) @as(Str, "") else "s" });
        cursor = @min(hi, lines.len);
        @memset(keep[lo - 1 .. cursor], true);
    }
    return keep;
}
