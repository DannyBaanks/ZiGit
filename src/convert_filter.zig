//! Only repository/user configuration supplies commands. The attribute
//! selects a driver, and %f expands to one shell-quoted pathname.
const std = @import("std");
const ci = @import("cmd_index.zig");
const State = ci.State;
const Str = []const u8;
const Value = @import("attr.zig").Value;

fn expand(s: *State, command: Str, path: Str) !Str {
    if (std.mem.indexOfScalar(u8, command, '%') == null) return command;
    var out = std.Io.Writer.Allocating.init(s.ctx.gpa);
    const w = &out.writer;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        if (command[i] == '%' and i + 1 < command.len) switch (command[i + 1]) {
            'f' => {
                try w.writeByte('\'');
                for (path) |c| {
                    if (c == '\'' or c == '!') try w.writeAll(&.{ '\'', '\\', c, '\'' }) else try w.writeByte(c);
                }
                try w.writeByte('\'');
                i += 1;
                continue;
            },
            '%' => i += 1,
            else => {},
        };
        try w.writeByte(command[i]);
    }
    return out.written();
}

// Positional writes leave the input descriptor at offset zero. An anonymous
// input file lets commands produce arbitrary output before reading stdin,
// or exit without reading it. No filename, lock or pipe writer to clean up.
fn run(s: *State, cmd: Str, data: Str, filter_name: ?Str) !?Str {
    const io = s.ctx.io;
    // Elsewhere there is no memfd: a named file in the git directory, created
    // exclusively and removed once the filter has exited (Windows cannot
    // delete a file that is still open).
    var name_buf: [40]u8 = undefined;
    var temp_name: ?Str = null;
    const input = if (@import("builtin").os.tag == .linux) blk: {
        const linux = std.os.linux;
        const fd = linux.memfd_create("zigit-filter", linux.MFD.CLOEXEC);
        if (linux.errno(fd) != .SUCCESS) return error.FilterInput;
        break :blk std.Io.File{ .handle = @intCast(fd), .flags = .{ .nonblocking = false } };
    } else blk: {
        var n: u32 = 0;
        while (true) : (n += 1) {
            const name = try std.fmt.bufPrint(&name_buf, "zigit-filter-{d}.tmp", .{n});
            const f = s.repo.dir.createFile(io, name, .{ .read = true, .exclusive = true }) catch |e| switch (e) {
                error.PathAlreadyExists => if (n < 1000) continue else return error.FilterInput,
                else => return error.FilterInput,
            };
            temp_name = name;
            break :blk f;
        }
    };
    defer if (temp_name) |name| s.repo.dir.deleteFile(io, name) catch {};
    defer input.close(io);
    try input.writePositionalAll(io, data, 0);
    try s.ctx.err.flush();
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", cmd }, .cwd = .{ .path = s.root }, .stdin = .{ .file = input }, .stdout = .pipe });
    defer child.kill(io);
    var buf: [8192]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buf);
    const output = try reader.interface.allocRemaining(s.ctx.gpa, .unlimited);
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| {
            if (code == 0) return output;
            if (filter_name) |name| try s.ctx.err.print("error: external filter '{s}' failed {d}\n", .{ name, code });
        },
        else => {},
    }
    return null;
}

pub fn apply(s: *State, path: Str, driver: Value, data: Str, comptime direction: Str) !Str {
    if (driver != .value) return data;
    const section = try std.mem.concat(s.ctx.gpa, u8, &.{ "filter.", driver.value });
    const required = ci.enabled(s.cfg.get(section, "required"), false);
    const command = s.cfg.get(section, direction) orelse "";
    const process = s.cfg.get(section, "process") orelse "";
    if (command.len != 0 and process.len == 0) {
        const cmd = try expand(s, command, path);
        if (try run(s, cmd, data, command)) |bytes| return bytes;
        try s.ctx.err.print("error: external filter '{s}' failed\n", .{command});
    }
    if (!required) return data;
    if (comptime std.mem.eql(u8, direction, "clean")) return s.fatal("{s}: clean filter '{s}' failed", .{ path, driver.value });
    return s.fatal("{s}: smudge filter {s} failed", .{ path, driver.value });
}

const Change = @import("diff_output.zig").Change;

/// Change only the displayed data. Patch headers and raw records retain
/// the original blob IDs. A textconv receives a filename, just like Git.
pub fn prepareDiff(s: *State, c: *Change, textconv: bool) !void {
    const driver = (try @import("attr.zig").lookup(s, c.path())).get("diff");
    switch (driver) {
        .unset => c.binary = true,
        .set => c.binary = false,
        .unspecified => {},
        .value => |name| {
            const section = try std.mem.concat(s.ctx.gpa, u8, &.{ "diff.", name });
            if (s.cfg.get(section, "binary")) |v| c.binary = ci.enabled(v, false);
            if (!textconv or c.old.oid.eql(c.new.oid)) return;
            const command = s.cfg.get(section, "textconv") orelse return;
            if (command.len == 0) return;
            const cmd = try std.mem.concat(s.ctx.gpa, u8, &.{ command, " /proc/self/fd/0" });
            for ([_]*@import("diff_output.zig").File{ &c.old, &c.new }) |file| {
                if (file.mode & 0o170000 != 0o100000) continue;
                file.data = try run(s, cmd, try file.load(s.repo), null) orelse return s.fatal("unable to read files to diff", .{});
            }
            c.binary = false;
        },
    }
}
