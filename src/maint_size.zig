const std = @import("std");

pub fn display(a: std.mem.Allocator, size: u64, human: bool) ![]const u8 {
    if (!human) return std.fmt.allocPrint(a, "{d}", .{size / 1024});
    if (size < 1024) return std.fmt.allocPrint(a, "{d} bytes", .{size});
    var scale: u64 = 1024;
    for ("KMGTPE") |unit| {
        if (size / scale < 1024) return std.fmt.allocPrint(a, "{d}.{d:0>2} {c}iB", .{ size / scale, (@as(u128, size) % scale) * 100 / scale, unit });
        scale *= 1024;
    }
    unreachable;
}
