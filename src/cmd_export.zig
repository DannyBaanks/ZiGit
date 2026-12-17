const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = @import("worktree.zig").eq;

pub fn handles(cmd: Str) bool {
    return eq(cmd, "commit-graph") or eq(cmd, "var") or eq(cmd, "update-server-info") or eq(cmd, "replace") or eq(cmd, "fast-import") or eq(cmd, "fast-export") or eq(cmd, "bundle") or eq(cmd, "archive") or eq(cmd, "get-tar-commit-id");
}

pub fn run(c: *Ctx, cmd: Str, args: Args) void {
    execute(c, cmd, args) catch |err| switch (err) {
        error.Reported => c.exit(128),
        error.ReplaceFailed => c.exit(255),
        error.Rejected => c.exit(1),
        error.Usage => c.usage(cmd),
        else => c.die("{s}: {t}", .{ cmd, err }),
    };
}

fn execute(c: *Ctx, cmd: Str, args: Args) !void {
    if (eq(cmd, "commit-graph")) return @import("export_graph.zig").run(c, args);
    if (eq(cmd, "var")) return @import("export_var.zig").run(c, args);
    if (eq(cmd, "update-server-info")) {
        var force = false;
        for (args) |arg| {
            if (eq(arg, "-f") or eq(arg, "--force")) force = true else if (eq(arg, "--no-force")) force = false else c.usage("git update-server-info [-f | --force]");
        }
        var r = c.openRepo();
        defer r.deinit();
        var g: @import("maint.zig").Graph = .{ .r = &r, .c = c };
        return @import("cmd_maint.zig").serverInfo(&g, force);
    }
    if (eq(cmd, "replace")) return @import("export_replace.zig").run(c, args);
    if (eq(cmd, "fast-import") or eq(cmd, "fast-export")) return @import("export_fast.zig").run(c, args, eq(cmd, "fast-import"));
    if (eq(cmd, "bundle")) return @import("export_bundle.zig").run(c, args);
    if (eq(cmd, "archive")) return @import("export_archive.zig").run(c, args);
    if (args.len != 0) return error.Usage;
    var buf: [1024]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(c.io, &.{});
    input.interface.readSliceAll(&buf) catch c.die("git get-tar-commit-id: EOF before reading tar header: No such file or directory", .{});
    if (buf[156] != 'g') c.exit(1);
    for ([_]usize{ 40, 64 }) |n| {
        const key: Str = if (n == 40) "52 comment=" else "76 comment=";
        if (std.mem.startsWith(u8, buf[512..], key)) return c.out.writeAll(buf[512 + key.len ..][0 .. n + 1]);
    }
    c.exit(1);
}
