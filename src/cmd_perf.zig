const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Graph = @import("maint.zig").Graph;
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = @import("transport.zig").eq;
const starts = @import("transport.zig").starts;

pub fn run(c: *Ctx, cmd: Str, args: Args) void {
    execute(c, cmd, args) catch |e| switch (e) {
        error.NoPacks => c.exit(1),
        else => c.die("{s}: {t}", .{ cmd, e }),
    };
}
fn execute(c: *Ctx, cmd: Str, args: Args) !void {
    var r = c.openRepo();
    defer r.deinit();
    var g: Graph = .{ .c = c, .r = &r };
    if (eq(cmd, "multi-pack-index")) return @import("midx_store.zig").run(&g, args);
    return error.UnknownCommand;
}
