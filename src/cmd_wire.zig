const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const eq = @import("transport.zig").eq;
const Str = []const u8;

pub fn handles(cmd: Str) bool {
    return eq(cmd, "send-pack") or eq(cmd, "fetch-pack") or eq(cmd, "credential-cache") or eq(cmd, "credential-cache--daemon");
}

pub fn run(c: *Ctx, cmd: Str, args: []const [:0]const u8) !void {
    if (eq(cmd, "send-pack") or eq(cmd, "fetch-pack")) {
        @import("wire_pack.zig").run(c, eq(cmd, "send-pack"), args) catch |err| switch (err) {
            error.Rejected => c.exit(if (eq(cmd, "send-pack")) 255 else 1),
            error.Reported, error.RemoteError => c.exit(128),
            error.Usage => c.usage(if (eq(cmd, "send-pack")) "git send-pack [options] <repository> [<ref>...]" else "git fetch-pack [options] <repository> [<ref>...]"),
            else => return err,
        };
        return;
    }
    if (@import("builtin").os.tag != .linux) return error.UnsupportedPlatform;
    return @import("wire_cache.zig").run(c, eq(cmd, "credential-cache--daemon"), args);
}
