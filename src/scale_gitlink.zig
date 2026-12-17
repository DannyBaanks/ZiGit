//! Read the checked-out revision of an existing gitlink. A directory
//! without a repository represents an uninitialized link and keeps its ID.
const std = @import("std");
const repo = @import("repo.zig");
const refs = @import("refs.zig");
const State = @import("cmd_index.zig").State;
const Oid = @import("object.zig").Oid;

pub fn head(s: *State, path: []const u8) !?Oid {
    const ctx = s.ctx;
    const base = try s.workPath(path);
    const dot = try std.fs.path.join(ctx.gpa, &.{ base, ".git" });
    const st = std.Io.Dir.cwd().statFile(ctx.io, dot, .{ .follow_symlinks = false }) catch |e| return if (e == error.FileNotFound) null else e;
    const dir = switch (st.kind) {
        .directory => dot,
        .file => (try repo.readGitfile(ctx.io, ctx.gpa, base, dot)) orelse return null,
        else => return null,
    };
    var nested = @import("transport.zig").open(ctx, dir) catch return null;
    defer nested.deinit();
    if (nested.algo != s.repo.algo) return null;
    var store: refs.Store = .{ .repo = &nested };
    return (try store.follow("HEAD")).value.oid;
}
