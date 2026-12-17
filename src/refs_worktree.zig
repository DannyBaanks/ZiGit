//! The files backend separates each worktree's administrative directory
//! from the common repository named by its commondir file.
const std = @import("std");
const Dir = std.Io.Dir;
const Str = []const u8;

pub const Common = struct {
    path: Str,
    dir: Dir,

    pub fn close(common: Common, io: std.Io, gpa: std.mem.Allocator) void {
        var dir = common.dir;
        dir.close(io);
        gpa.free(common.path);
    }
};

pub fn openCommon(io: std.Io, gpa: std.mem.Allocator, dir: Dir, path: Str) error{ NotARepository, OutOfMemory }!?Common {
    var buf: [4096]u8 = undefined;
    const data = dir.readFile(io, "commondir", &buf) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return error.NotARepository,
    };
    const name = std.mem.trimEnd(u8, data, "\r\n");
    if (name.len == 0 or data.len == buf.len or std.mem.indexOfScalar(u8, name, 0) != null)
        return error.NotARepository;
    const root = try std.fs.path.resolve(gpa, &.{ path, name });
    errdefer gpa.free(root);
    return .{ .path = root, .dir = Dir.openDirAbsolute(io, root, .{}) catch return error.NotARepository };
}

fn under(path: Str, prefix: Str) bool {
    return std.mem.startsWith(u8, path, prefix) and (path.len == prefix.len or path[prefix.len] == '/');
}

// Pseudorefs (including HEAD) are private. Regular refs are shared except
// for the three private namespaces documented in git-worktree(1).
pub fn sharedRef(name: Str) bool {
    return under(name, "refs") and !under(name, "refs/bisect") and
        !under(name, "refs/worktree") and !under(name, "refs/rewritten");
}

pub fn sharedPath(path: Str) bool {
    if (under(path, "refs")) return sharedRef(path);
    if (under(path, "logs/refs")) return sharedRef(path[5..]);
    if (under(path, "logs")) return !under(path, "logs/HEAD") and !under(path, "logs/refs");
    for ([_]Str{ "packed-refs", "config", "objects", "hooks", "worktrees", "modules", "branches", "shallow" }) |prefix| {
        if (under(path, prefix)) return true;
    }
    return under(path, "info") and !under(path, "info/sparse-checkout");
}
