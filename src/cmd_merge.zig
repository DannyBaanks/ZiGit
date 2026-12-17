const std = @import("std");
const ci = @import("cmd_index.zig");
const refs = @import("refs.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const Ctx = @import("main.zig").Ctx;
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
pub fn handles(cmd: Str, args: Args) bool {
    if (eq(cmd, "read-tree") and @import("cmd_checkout.zig").mergeArgs(args)) {
        var n: usize = 0;
        for (args) |arg| if (!std.mem.startsWith(u8, arg, "-")) {
            n += 1;
        };
        return n == 3;
    }
    return false;
}
pub fn run(ctx: *Ctx, cmd: Str, args: Args) void {
    var r = ctx.openRepo();
    const cwd = std.process.currentPathAlloc(ctx.io, ctx.gpa) catch ctx.die("cannot get cwd", .{});
    var s = ci.initState(ctx, &r, cwd) catch |e| ctx.die("{t}", .{e});
    s.cfg = refs.readConfig(&r) catch |e| ctx.die("{t}", .{e});
    execute(&s, cmd, args) catch |e| switch (e) {
        error.Reported => ctx.exit(128),
        error.Refused => ctx.exit(1),
        error.Usage => ctx.exit(129),
        else => ctx.die("{s}: {t}", .{ cmd, e }),
    };
    ctx.exit(s.code);
}
fn execute(s: *ci.State, cmd: Str, args: Args) !void {
    if (eq(cmd, "read-tree")) return @import("merge_tree.zig").read(s, args);
}
