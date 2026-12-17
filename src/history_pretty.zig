//! Apply field widths to the next substitution, leaving literal bytes alone.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;
const eq = @import("history.zig").eq;
pub const Pad = struct {
    alignment: enum { left, right, center },
    trunc: enum { none, left, right, middle } = .none,
    width: usize,

    pub fn parse(text: Str) ?Pad {
        const paren = mem.indexOfScalar(u8, text, '(') orelse return null;
        const key = text[0..paren];
        var parts = mem.splitScalar(u8, text[paren + 1 ..], ',');
        var p = Pad{
            .alignment = if (eq(key, "<")) .left else if (eq(key, ">") or eq(key, ">>")) .right else if (eq(key, "><")) .center else return null,
            .width = std.fmt.parseInt(u16, parts.next() orelse return null, 10) catch return null,
        };
        if (parts.next()) |mode| p.trunc = if (eq(mode, "trunc")) .right else if (eq(mode, "ltrunc")) .left else if (eq(mode, "mtrunc")) .middle else return null;
        return p;
    }
    pub fn apply(p: Pad, w: *std.Io.Writer, at: usize) !void {
        const len = w.end - at;
        if (len > p.width and p.width >= 2 and p.trunc != .none) {
            const keep = p.width - 2;
            const left = switch (p.trunc) {
                .left => 0,
                .middle => keep / 2,
                else => keep,
            };
            const right = keep - left;
            mem.copyForwards(u8, w.buffer[at + left + 2 ..][0..right], w.buffer[w.end - right .. w.end]);
            @memcpy(w.buffer[at + left ..][0..2], "..");
            w.end = at + p.width;
        } else if (len < p.width) {
            const pad = p.width - len;
            const left = switch (p.alignment) {
                .left => 0,
                .right => pad,
                .center => pad / 2,
            };
            try w.splatByteAll(' ', pad);
            mem.copyBackwards(u8, w.buffer[at + left ..][0..len], w.buffer[at..][0..len]);
            @memset(w.buffer[at..][0..left], ' ');
        }
    }
};
