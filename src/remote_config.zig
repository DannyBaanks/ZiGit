//! Stage related config edits in memory and validate the snapshot again
//! under config.lock before publishing them together.
const std = @import("std");
const cfg = @import("config.zig");
const edit = @import("config_edit.zig");
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const Str = []const u8;
const Lock = @import("index.zig").Lock;
const fmt = @import("transport.zig").fmt;
const Filter = @import("cmd_config.zig").Filter;

pub const Editor = struct {
    c: *Ctx,
    file: Str,
    original: Str,
    data: Str,

    pub fn init(c: *Ctx, r: *const Repo) !Editor {
        const dir = if (r.common) |shared| shared.path else r.path;
        const file = try std.fs.path.join(c.gpa, &.{ dir, "config" });
        if ((try std.Io.Dir.cwd().statFile(c.io, file, .{ .follow_symlinks = false })).kind != .file) return error.UnsafeConfig;
        const data = try std.Io.Dir.cwd().readFileAlloc(c.io, file, c.gpa, .unlimited);
        return .{ .c = c, .file = file, .original = data, .data = data };
    }
    pub fn section(e: *Editor, name: Str, new: ?Str) !void {
        var out: std.Io.Writer.Allocating = .init(e.c.gpa);
        const parsed = try cfg.parse(e.c.gpa, e.data);
        try edit.sectionEdit(&out.writer, e.data, &parsed, name, new);
        e.data = out.written();
    }
    pub fn set(e: *Editor, key: Str, value: ?Str) !void {
        try e.change(key, value, false, .{});
    }
    pub fn change(e: *Editor, key: Str, value: ?Str, append: bool, filter: Filter) !void {
        const a = e.c.gpa;
        var out: std.Io.Writer.Allocating = .init(a);
        const parsed = try cfg.parse(a, e.data);
        try edit.change(a, &out.writer, e.data, &parsed, .{ .key = key, .value = value, .append = append, .multiple = value == null }, filter);
        e.data = out.written();
    }
    pub fn publish(e: *Editor) !void {
        const c = e.c;
        var lock = try Lock.acquire(c.io, fmt(c, "{s}.lock", .{e.file}), e.file);
        defer lock.deinit(c.io);
        const actual = try std.Io.Dir.cwd().readFileAlloc(c.io, e.file, c.gpa, .unlimited);
        if (!std.mem.eql(u8, e.original, actual)) return error.ConfigChanged;
        const mode = (try std.Io.Dir.cwd().statFile(c.io, e.file, .{})).permissions;
        try lock.file.setPermissions(c.io, @import("repo.zig").permissionsFromMode(@import("repo.zig").modeOf(mode) & 0o777));
        try lock.commit(c.io, e.data);
    }
};

pub fn track(c: *Ctx, r: *const Repo, branch: Str, remote: Str, merge: Str, quiet: bool) !void {
    var e = try Editor.init(c, r);
    try e.set(fmt(c, "branch.{s}.remote", .{branch}), remote);
    try e.set(fmt(c, "branch.{s}.merge", .{branch}), merge);
    try e.publish();
    const short = if (std.mem.startsWith(u8, merge, "refs/heads/")) merge[11..] else merge;
    const target = if (std.mem.eql(u8, remote, ".")) short else fmt(c, "{s}/{s}", .{ remote, short });
    if (!quiet) try c.out.print("branch '{s}' set up to track '{s}'.\n", .{ branch, target });
}
