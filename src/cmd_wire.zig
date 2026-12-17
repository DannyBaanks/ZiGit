const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const eq = @import("transport.zig").eq;
const Str = []const u8;

pub fn handles(cmd: Str) bool {
    return eq(cmd, "credential-cache") or eq(cmd, "credential-cache--daemon");
}

pub fn run(c: *Ctx, cmd: Str, args: []const [:0]const u8) !void {
    if (@import("builtin").os.tag != .linux) return error.UnsupportedPlatform;
    return @import("wire_cache.zig").run(c, eq(cmd, "credential-cache--daemon"), args);
}
