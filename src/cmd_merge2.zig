const std = @import("std");
const rr = @import("merge2.zig");
const help = "usage: git rerere [clear | forget <pathspec>... | diff | status | remaining | gc]\n\n    --[no-]rerere-autoupdate\n                          register clean resolutions in index\n\n";
pub fn run(ctx: *@import("main.zig").Ctx, args: []const [:0]const u8) !void {
    if (args.len == 1 and std.mem.eql(u8, args[0], "-h")) {
        try ctx.out.writeAll(help);
        ctx.exit(129);
    }
    var repo = ctx.openRepo();
    var s = try @import("cmd_index.zig").initState(ctx, &repo, try std.process.currentPathAlloc(ctx.io, ctx.gpa));
    var auto: ?bool = null;
    for (args, 0..) |arg, i| {
        if (rr.option(arg, &auto)) continue;
        for ([_][]const u8{ "status", "remaining", "diff", "clear", "forget", "gc" }) |cmd| {
            if (std.mem.eql(u8, cmd, arg)) return rr.run(&s, cmd, args[i + 1 ..], auto);
        }
        if (std.mem.startsWith(u8, arg, "--")) try ctx.err.print("error: unknown option `{s}'\n", .{arg[2..]});
        try ctx.err.writeAll(help);
        ctx.exit(129);
    }
    try rr.run(&s, "", &.{}, auto);
}
pub const rangeDiff = @import("merge2_range.zig").run;
