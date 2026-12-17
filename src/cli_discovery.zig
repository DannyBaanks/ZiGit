const std = @import("std");
const linux = std.os.linux;
const Str = []const u8;
const mem = std.mem;
const path = std.fs.path;
const Ctx = @import("main.zig").Ctx;
const repo = @import("repo.zig");

fn stat(p: Str) ?linux.Statx {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{p}) catch return null;
    var st: linux.Statx = undefined;
    if (linux.statx(linux.AT.FDCWD, z, linux.AT.SYMLINK_NOFOLLOW, .BASIC_STATS, &st) != 0) return null;
    return st;
}
pub fn boundary(child: Str, parent: Str) bool {
    if (@import("builtin").os.tag != .linux) return false;
    const x = stat(child) orelse return true;
    const y = stat(parent) orelse return true;
    return x.dev_major != y.dev_major or x.dev_minor != y.dev_minor;
}
pub fn ceiling(io: std.Io, a: mem.Allocator, list: Str, dir: Str) bool {
    var resolve = true;
    var it = mem.splitScalar(u8, list, path.delimiter);
    while (it.next()) |item| {
        if (item.len == 0) resolve = false;
        if (!path.isAbsolute(item)) continue;
        const p = if (resolve) std.Io.Dir.cwd().realPathFileAlloc(io, item, a) catch continue else path.resolve(a, &.{item}) catch continue;
        defer a.free(p);
        if (mem.eql(u8, p, dir)) return true;
    }
    return false;
}
fn owned(c: *Ctx, p: Str) bool {
    const st = stat(p) orelse return false;
    const uid = linux.geteuid();
    if (uid == st.uid) return true;
    return uid == 0 and st.uid == (std.fmt.parseInt(u32, c.env.get("SUDO_UID") orelse "", 10) catch return false);
}
pub fn check(c: *Ctx) !void {
    if (@import("builtin").os.tag != .linux or c.env.contains("GIT_DIR")) return;
    const here = try std.process.currentPathAlloc(c.io, c.gpa);
    var root: ?Str = null;
    const dir = repo.discoverFrom(c.io, c.gpa, here, c.env.get("GIT_CEILING_DIRECTORIES"), &root, c.env.get("GIT_DISCOVERY_ACROSS_FILESYSTEM")) catch return;
    const tree = root orelse if (mem.eql(u8, path.basename(dir), ".git")) path.dirname(dir).? else dir;
    if (!@import("refs.zig").boolean(c.env.get("GIT_TEST_ASSUME_DIFFERENT_OWNER"), false) and owned(c, tree) and owned(c, dir) and (root == null or owned(c, try path.join(c.gpa, &.{ tree, ".git" })))) return;
    const cfg = try @import("cmd_config.zig").read(c, null);
    var safe = false;
    for (cfg.entries.items) |e| {
        if (!mem.eql(u8, e.name, "safe.directory")) continue;
        if (e.value.len == 0) safe = false;
        const value = if (mem.startsWith(u8, e.value, "~/")) try path.join(c.gpa, &.{ c.env.get("HOME") orelse continue, e.value[2..] }) else e.value;
        if (mem.eql(u8, value, "*") or mem.eql(u8, value, tree)) safe = true;
    }
    if (!safe) c.die("detected dubious ownership in repository at '{s}'\nTo add an exception for this directory, call:\n\n\tgit config --global --add safe.directory {s}", .{ tree, try quotePretty(c.gpa, tree) });
}

/// git's sq_quote_buf_pretty: leave the value bare when every byte is
/// alphanumeric or one of `+,-./:=@_^`, otherwise single-quote it.
fn quotePretty(a: std.mem.Allocator, value: []const u8) ![]const u8 {
    const bare = value.len > 0 and for (value) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "+,-./:=@_^", ch) == null) break false;
    } else true;
    return if (bare) value else @import("cli_config.zig").quote(a, value);
}
