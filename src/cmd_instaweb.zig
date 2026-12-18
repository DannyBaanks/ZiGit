//! `git instaweb`: git ships it as a shell script that configures a web server
//! for gitweb. Run that script with every `git` it calls answered by this binary.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const Args = []const [:0]const u8;

pub fn handles(cmd: Str) bool {
    return std.mem.eql(u8, cmd, "instaweb");
}

pub fn run(c: *Ctx, args: Args) noreturn {
    const exec_path = c.env.get("GIT_EXEC_PATH") orelse "/usr/lib/git-core";
    const script = std.fmt.allocPrint(c.gpa, "{s}/git-instaweb", .{exec_path}) catch c.die("out of memory", .{});
    std.Io.Dir.cwd().access(c.io, script, .{}) catch c.die("'instaweb' needs {s}, which is not installed", .{script});
    const exe = std.process.executablePathAlloc(c.io, c.gpa) catch c.die("cannot find the zigit executable", .{});
    var env = c.env.clone(c.gpa) catch c.die("out of memory", .{});
    env.put("ZIGIT_EXE", exe) catch c.die("out of memory", .{});
    env.put("ZIGIT_INSTAWEB", script) catch c.die("out of memory", .{});
    const path = std.fmt.allocPrint(c.gpa, "{s}:{s}", .{ exec_path, c.env.get("PATH") orelse "/usr/bin:/bin" }) catch c.die("out of memory", .{});
    env.put("PATH", path) catch c.die("out of memory", .{});
    var argv: std.ArrayList(Str) = .empty;
    for ([_]Str{ "/bin/sh", "-c", "git() { \"$ZIGIT_EXE\" \"$@\"; }; . \"$ZIGIT_INSTAWEB\"", "git-instaweb" }) |a| argv.append(c.gpa, a) catch c.die("out of memory", .{});
    for (args) |a| argv.append(c.gpa, a) catch c.die("out of memory", .{});
    c.out.flush() catch {};
    c.err.flush() catch {};
    var proc = std.process.spawn(c.io, .{ .argv = argv.items, .environ_map = &env }) catch |e| c.die("instaweb: {t}", .{e});
    const term = proc.wait(c.io) catch |e| c.die("instaweb: {t}", .{e});
    c.exit(switch (term) {
        .exited => |code| code,
        else => 128,
    });
}
