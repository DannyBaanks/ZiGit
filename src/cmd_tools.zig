const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const eq = @import("history.zig").eq;
const Str = []const u8;
const Args = []const [:0]const u8;

pub fn handles(cmd: Str) bool {
    return eq(cmd, "filter-branch") or eq(cmd, "quiltimport");
}

pub fn run(ctx: *Ctx, cmd: Str, args: Args) void {
    execute(ctx, cmd, args) catch |err| switch (err) {
        error.Refused => ctx.exit(1),
        error.Nothing => ctx.exit(2),
        error.Reported => ctx.exit(128),
        else => ctx.die("{s}: {t}", .{ cmd, err }),
    };
}

fn execute(ctx: *Ctx, cmd: Str, args: Args) !void {
    if (eq(cmd, "filter-branch")) return @import("tools_filter.zig").run(ctx, args);
    if (eq(cmd, "quiltimport")) return @import("tools_quilt.zig").run(ctx, args);
    unreachable;
}
