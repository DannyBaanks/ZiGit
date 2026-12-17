//! Binary pkt-lines. The caller owns the scratch space, including on malformed input.
const std = @import("std");
pub const max = 65520 - 4;
pub const Packet = union(enum) { flush, delim, end, data: []const u8, failure: []const u8 };

pub fn read(r: *std.Io.Reader, buf: *[max]u8) !Packet {
    var header: [4]u8 = undefined;
    try r.readSliceAll(&header);
    var n: usize = 0;
    for (header) |c| n = n * 16 + (std.fmt.charToDigit(c, 16) catch return error.BadLength);
    switch (n) {
        0 => return .flush,
        1 => return .delim,
        2 => return .end,
        4...max + 4 => {},
        else => return error.BadLength,
    }
    const data = buf[0 .. n - 4];
    try r.readSliceAll(data);
    if (std.mem.startsWith(u8, data, "ERR ")) return .{ .failure = data[4..] };
    return .{ .data = data };
}

pub fn write(w: *std.Io.Writer, data: []const u8) !void {
    if (data.len > max) return error.TooLong;
    try w.print("{x:0>4}", .{data.len + 4});
    try w.writeAll(data);
}
pub fn control(w: *std.Io.Writer, p: Packet) !void {
    try w.writeAll(switch (p) {
        .flush => "0000",
        .delim => "0001",
        .end => "0002",
        else => return error.InvalidControl,
    });
}
pub fn fuzz(data: []const u8) void {
    var r = std.Io.Reader.fixed(data);
    var buf: [max]u8 = undefined;
    while (read(&r, &buf)) |_| {} else |_| {}
}
test "pkt-line binary, controls and errors" {
    var buf: [max]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try write(&w, "a\x00");
    try control(&w, .flush);
    try control(&w, .delim);
    try control(&w, .end);
    try write(&w, "ERR bad");
    try std.testing.expectEqualStrings("0006a\x00000000010002000bERR bad", w.buffered());
    var r = std.Io.Reader.fixed(w.buffered());
    var tmp: [max]u8 = undefined;
    try std.testing.expectEqualStrings("a\x00", (try read(&r, &tmp)).data);
    try std.testing.expect((try read(&r, &tmp)) == .flush);
    try std.testing.expect((try read(&r, &tmp)) == .delim);
    try std.testing.expect((try read(&r, &tmp)) == .end);
    try std.testing.expectEqualStrings("bad", (try read(&r, &tmp)).failure);
    for ([_][]const u8{ "0003", "fff1", "ffff", "0_04", "-004", "000g" }) |bad| {
        r = .fixed(bad);
        try std.testing.expectError(error.BadLength, read(&r, &tmp));
    }
    r = .fixed("fff0short");
    try std.testing.expectError(error.EndOfStream, read(&r, &tmp));
    var large: [max + 4]u8 = undefined;
    w = .fixed(&large);
    @memset(&tmp, 0);
    try write(&w, &tmp);
    try std.testing.expectError(error.TooLong, write(&w, &large));
    r = .fixed(&large);
    try std.testing.expectEqual(max, (try read(&r, &tmp)).data.len);
}
