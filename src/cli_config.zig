const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const mem = std.mem;
const path = std.fs.path;

pub fn quote(a: mem.Allocator, value: Str) !Str {
    var buf: std.ArrayList(u8) = .empty;
    try buf.append(a, '\'');
    for (value) |ch| {
        if (ch == '\'' or ch == '!') try buf.appendSlice(a, &.{ '\'', '\\', ch, '\'' }) else try buf.append(a, ch);
    }
    try buf.append(a, '\'');
    return buf.items;
}

fn unquote(a: mem.Allocator, rest: *Str) !Str {
    var buf: std.ArrayList(u8) = .empty;
    while (rest.len > 0 and rest.*[0] == '\'') {
        const end = mem.indexOfScalarPos(u8, rest.*, 1, '\'') orelse return error.BadParameter;
        try buf.appendSlice(a, rest.*[1..end]);
        rest.* = rest.*[end + 1 ..];
        if (rest.len < 2 or rest.*[0] != '\\' or (rest.*[1] != '\'' and rest.*[1] != '!')) return buf.items;
        try buf.append(a, rest.*[1]);
        rest.* = rest.*[2..];
    }
    return error.BadParameter;
}

pub const Param = struct { key: Str, value: ?Str };
pub fn next(a: mem.Allocator, rest: *Str) !Param {
    const key = try unquote(a, rest);
    var p: Param = .{ .key = key, .value = null };
    if (rest.len > 0 and rest.*[0] == '=') {
        rest.* = rest.*[1..];
        if (rest.len > 0 and rest.*[0] == '\'') p.value = try unquote(a, rest);
    } else if (mem.indexOfScalar(u8, key, '=')) |i| {
        p.key = key[0..i];
        p.value = key[i + 1 ..];
    }
    if (rest.len > 0 and !std.ascii.isWhitespace(rest.*[0])) return error.BadParameter;
    rest.* = mem.trimStart(u8, rest.*, &std.ascii.whitespace);
    return p;
}
