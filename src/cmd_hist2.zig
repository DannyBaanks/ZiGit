const std = @import("std");
const eq = @import("history.zig").eq;
const Ctx = @import("main.zig").Ctx;
const ci = @import("cmd_index.zig");
const Str = []const u8;
pub const Args = []const [:0]const u8;

pub fn handles(cmd: Str) bool {
    for ([_]Str{ "blame", "annotate", "bisect", "notes", "show-branch", "cherry", "whatchanged", "fmt-merge-msg", "mktag", "merge-tree" }) |name| {
        if (eq(cmd, name)) return true;
    }
    return false;
}

pub fn run(ctx: *Ctx, cmd: Str, args: Args) void {
    var repo = ctx.openRepo();
    execute(ctx, &repo, cmd, args) catch |e| switch (e) {
        error.Reported => ctx.exit(128),
        error.Refused => ctx.exit(1),
        error.Usage => ctx.usage("git <command> [<options>] [<rev>] [--] <file>"),
        else => ctx.die("{s}: {t}", .{ cmd, e }),
    };
}

fn execute(ctx: *Ctx, repo: *@import("repo.zig").Repo, cmd: Str, args: Args) !void {
    var s = try ci.initState(ctx, repo, try std.process.currentPathAlloc(ctx.io, ctx.gpa));
    s.cfg = try @import("cmd_config.zig").read(ctx, repo);
    if (eq(cmd, "merge-tree")) return @import("hist2_tree.zig").run(&s, args);
    if (eq(cmd, "mktag")) return @import("hist2_tools.zig").mktag(&s, args);
    if (eq(cmd, "fmt-merge-msg")) return @import("hist2_tools.zig").fmtMerge(&s, args);
    if (eq(cmd, "cherry")) return @import("hist2_tools.zig").cherry(&s, args);
    if (eq(cmd, "whatchanged")) return @import("hist2_tools.zig").whatchanged(&s, args);
    if (eq(cmd, "show-branch")) return @import("hist2_branch.zig").run(&s, args);
    if (eq(cmd, "notes")) return @import("hist2_notes.zig").run(&s, args);
    if (eq(cmd, "bisect")) return @import("hist2_bisect.zig").run(&s, args);
    return @import("hist2_blame.zig").run(&s, args, eq(cmd, "annotate"));
}
