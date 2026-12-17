const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;

pub fn fail(c: *Ctx, comptime fmt: Str, args: anytype) error{Refused} {
    c.err.print(fmt ++ "\n", args) catch {};
    return error.Refused;
}

pub fn hex(a: std.mem.Allocator, id: @import("object.zig").Oid) !Str {
    var buf: [64]u8 = undefined;
    return a.dupe(u8, id.hex(&buf));
}

// Re-enter this binary for porcelain operations with a separate index.
pub fn child(c: *Ctx, dir: Str, env: *const std.process.Environ.Map, args: []const Str) !std.process.RunResult {
    const argv = try c.gpa.alloc(Str, args.len + 1);
    argv[0] = try std.process.executablePathAlloc(c.io, c.gpa);
    @memcpy(argv[1..], args);
    return std.process.run(c.gpa, c.io, .{ .argv = argv, .cwd = .{ .path = dir }, .environ_map = env });
}

pub fn checked(c: *Ctx, dir: Str, env: *const std.process.Environ.Map, args: []const Str) !Str {
    const result = try child(c, dir, env, args);
    try c.err.writeAll(result.stderr);
    if (!@import("sub.zig").ok(result)) return error.Refused;
    return result.stdout;
}
