const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const path = std.fs.path;
const cwd = std.Io.Dir.cwd;
const Lock = @import("index.zig").Lock;
const eq = @import("transport.zig").eq;

pub const Shared = struct {
    value: Str,
    mode: u16,
    pub fn parse(c: *Ctx, raw: ?Str) ?Shared {
        const v = raw orelse return null;
        if (eq(v, "umask") or eq(v, "0")) return null;
        if (eq(v, "group") or eq(v, "1")) return .{ .value = "1", .mode = 0o664 };
        if (eq(v, "all") or eq(v, "world") or eq(v, "everybody") or eq(v, "2")) return .{ .value = "2", .mode = 0o664 };
        if (@import("config.zig").boolWord(v)) |b| return if (b) .{ .value = "1", .mode = 0o664 } else null;
        const mode = std.fmt.parseInt(u16, v, 8) catch c.die("bad boolean config value '{s}' for 'core.sharedrepository'", .{v});
        if (mode & 0o600 != 0o600) c.die("problem with core.sharedRepository filemode value (0{s}).\nThe owner of files must always have read and write permissions.", .{v});
        return .{ .value = v, .mode = mode & 0o666 };
    }
    pub fn directory(s: Shared, c: *Ctx, dir: std.Io.Dir) !void {
        const mode = s.mode | ((s.mode & 0o444) >> 2) | 0o2000;
        try dir.setPermissions(c.io, @import("repo.zig").permissionsFromMode(mode));
    }
};

fn copyFile(c: *Ctx, file: Str, data: Str, mode: ?std.Io.File.Permissions) !void {
    if (cwd().statFile(c.io, file, .{ .follow_symlinks = false })) |_| return else |err| if (err != error.FileNotFound) return err;
    var lock = try Lock.acquire(c.io, try std.mem.concat(c.gpa, u8, &.{ file, ".lock" }), file);
    defer lock.deinit(c.io);
    if (mode) |m| try lock.file.setPermissions(c.io, m);
    try lock.commit(c.io, data);
}
fn copy(c: *Ctx, src: std.Io.Dir, dest: Str, depth: usize) anyerror!void {
    if (depth > 64) return error.TemplateTooDeep;
    var it = src.iterate();
    while (try it.next(c.io)) |entry| {
        if (entry.name[0] == '.') continue;
        const file = try path.join(c.gpa, &.{ dest, entry.name });
        switch (entry.kind) {
            .directory => {
                try cwd().createDirPath(c.io, file);
                if ((try cwd().statFile(c.io, file, .{ .follow_symlinks = false })).kind != .directory) return error.NotDir;
                var sub = try src.openDir(c.io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer sub.close(c.io);
                try copy(c, sub, file, depth + 1);
            },
            .file => {
                const mode = (try src.statFile(c.io, entry.name, .{})).permissions;
                try copyFile(c, file, try src.readFileAlloc(c.io, entry.name, c.gpa, .unlimited), @import("repo.zig").permissionsFromMode(@import("repo.zig").modeOf(mode) & 0o777));
            },
            else => {},
        }
    }
}
pub fn templates(c: *Ctx, dest: Str, raw: ?Str) !void {
    if (raw) |name| {
        if (name.len == 0) return;
        const here = try std.process.currentPathAlloc(c.io, c.gpa);
        const base = if (std.mem.startsWith(u8, name, "~/")) try path.join(c.gpa, &.{ c.env.get("HOME") orelse here, name[2..] }) else try path.resolve(c.gpa, &.{ here, name });
        var src = cwd().openDir(c.io, base, .{ .iterate = true }) catch {
            try c.err.print("warning: templates not found in {s}\n", .{base});
            return;
        };
        defer src.close(c.io);
        if (std.mem.startsWith(u8, dest, base) and (dest.len == base.len or dest[base.len] == '/')) return error.RecursiveTemplate;
        return copy(c, src, dest, 0);
    }
    try copyFile(c, try path.join(c.gpa, &.{ dest, "description" }), "Unnamed repository; edit this file 'description' to name the repository.\n", null);
    try copyFile(c, try path.join(c.gpa, &.{ dest, "info/exclude" }), "# git ls-files --others --exclude-from=.git/info/exclude\n" ++
        "# Lines that start with '#' are comments.\n" ++
        "# For a project mostly in C, the following would be a good set of\n" ++
        "# exclude patterns (uncomment them if you want to use them):\n" ++
        "# *.[oa]\n# *~\n", null);
}
