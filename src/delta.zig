//! Git pack delta programs. Never reserve space based on an untrusted size.
const std = @import("std");
const List = std.ArrayList(u8);
const Alloc = std.mem.Allocator;

pub fn size(r: *std.Io.Reader, first: usize, start: u6) !usize {
    var n = first;
    var shift = start;
    while (true) {
        const b = try r.takeByte();
        const part: usize = b & 127;
        if (part > @as(usize, std.math.maxInt(usize)) >> shift) return error.Overflow;
        n |= part << shift;
        if (b < 128) return n;
        if (shift > 56) return error.Overflow;
        shift += 7;
    }
}

pub fn apply(a: Alloc, base: []const u8, code: []const u8, limit: usize) ![]u8 {
    var r = std.Io.Reader.fixed(code);
    if (try size(&r, 0, 0) != base.len) return error.BadBase;
    const target = try size(&r, 0, 0);
    if (target > limit) return error.TooLarge;
    var out: List = .empty;
    errdefer out.deinit(a);
    while (r.bufferedLen() > 0) {
        const op = try r.takeByte();
        if (op == 0) return error.BadOpcode;
        const chunk = if (op < 128) try r.take(op) else blk: {
            var fields: [7]u8 = @splat(0);
            for (&fields, 0..) |*b, i| if (op & (@as(u8, 1) << @intCast(i)) != 0) {
                b.* = try r.takeByte();
            };
            const offset: usize = std.mem.readInt(u32, fields[0..4], .little);
            const n = std.mem.readInt(u24, fields[4..7], .little);
            const len: usize = if (n == 0) 65536 else n;
            if (offset > base.len or len > base.len - offset) return error.BadCopy;
            break :blk base[offset..][0..len];
        };
        if (chunk.len > target - out.items.len) return error.BadResult;
        try out.appendSlice(a, chunk);
    }
    if (out.items.len != target) return error.BadResult;
    return out.toOwnedSlice(a);
}

pub fn putSize(a: Alloc, out: *List, value: usize) !void {
    var n = value;
    while (n >= 128) : (n >>= 7) try out.append(a, @as(u8, @truncate(n)) | 128);
    try out.append(a, @intCast(n));
}

fn copy(a: Alloc, out: *List, pos: usize, length: usize) !void {
    var off = pos;
    var left = length;
    while (left > 0) {
        const len = @min(left, 65536);
        var fields: [7]u8 = undefined;
        std.mem.writeInt(u32, fields[0..4], @intCast(off), .little);
        std.mem.writeInt(u24, fields[4..7], @intCast(len % 65536), .little);
        const at = out.items.len;
        try out.append(a, 128);
        for (fields, 0..) |b, i| if (b != 0) {
            out.items[at] |= @as(u8, 1) << @intCast(i);
            try out.append(a, b);
        };
        off += len;
        left -= len;
    }
}

/// Encode common ends as copies, with a literal middle.
pub fn encode(a: Alloc, base: []const u8, data: []const u8) ![]u8 {
    var out: List = .empty;
    errdefer out.deinit(a);
    try putSize(a, &out, base.len);
    try putSize(a, &out, data.len);
    const prefix = std.mem.indexOfDiff(u8, base, data) orelse base.len;
    var suffix: usize = 0;
    while (suffix < @min(base.len, data.len) - prefix and base[base.len - 1 - suffix] == data[data.len - 1 - suffix]) suffix += 1;
    try copy(a, &out, 0, prefix);
    var mid = data[prefix .. data.len - suffix];
    while (mid.len > 0) {
        const n = @min(mid.len, 127);
        try out.append(a, @intCast(n));
        try out.appendSlice(a, mid[0..n]);
        mid = mid[n..];
    }
    try copy(a, &out, base.len - suffix, suffix);
    return out.toOwnedSlice(a);
}

test "delta copy default length, insert and bounds" {
    const a = std.testing.allocator;
    const base = "x" ** 65536 ++ "tail";
    const data = "x" ** 65536 ++ "y" ** 130 ++ "tail";
    const code = try encode(a, base, data);
    defer a.free(code);
    const result = try apply(a, base, code, data.len);
    defer a.free(result);
    try std.testing.expectEqualSlices(u8, data, result);
    try std.testing.expectError(error.BadCopy, apply(a, "", "\x00\x01\x80", 10));
    try std.testing.expectError(error.BadResult, apply(a, "", "\x00\x02\x01x", 10));
    try std.testing.expectError(error.BadOpcode, apply(a, "", "\x00\x00\x00", 10));
}
