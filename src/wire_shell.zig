//! Restricted service commands and administrator-provided commands under HOME.
//! No evaluation of shell syntax, substitutions or aliases.
const std = @import("std");
const t = @import("transport.zig");
const eq = t.eq;
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;

fn custom(c: *Ctx, home: Str, line: Str) !?u8 {
    var words: std.ArrayList(Str) = .empty;
    var text = std.mem.trim(u8, line, " \t");
    while (text.len != 0) {
        var quote: u8 = 0;
        var arg: std.ArrayList(u8) = .empty;
        while (text.len != 0) {
            const ch = text[0];
            text = text[1..];
            if (quote == 0 and std.ascii.isWhitespace(ch)) break;
            if (quote == 0 and (ch == '\'' or ch == '"')) quote = ch else if (ch == quote) quote = 0 else if (ch == '\\' and quote != '\'') {
                if (text.len == 0) return null;
                try arg.append(c.gpa, text[0]);
                text = text[1..];
            } else try arg.append(c.gpa, ch);
        }
        if (quote != 0) return null;
        try words.append(c.gpa, arg.items);
        text = std.mem.trimStart(u8, text, " \t");
    }
    if (words.items.len == 0) return null;
    const name = words.items[0];
    if (name.len == 0 or name[0] == '.' or std.mem.indexOfAny(u8, name, "/\\\x00") != null) return null;
    words.items[0] = t.fmt(c, "git-shell-commands/{s}", .{name});
    var child = std.process.spawn(c.io, .{ .argv = words.items, .cwd = .{ .path = home }, .environ_map = c.env }) catch return null;
    return switch (try child.wait(c.io)) {
        .exited => |code| code,
        else => 128,
    };
}

pub fn run(c: *Ctx, args: []const [:0]const u8) !void {
    const home = c.env.get("HOME") orelse return error.NoHome;
    if (args.len == 2 and eq(args[0], "-c")) {
        const cmd = args[1];
        if (t.starts(cmd, "git-") or t.starts(cmd, "git ")) {
            const service = std.mem.sliceTo(cmd[4..], ' ');
            if (eq(service, "upload-pack") or eq(service, "receive-pack") or eq(service, "upload-archive")) {
                const start = service.len + 5;
                if (start >= cmd.len) c.die("bad argument", .{});
                var rest: Str = cmd[start..];
                const path = @import("cli_config.zig").unquote(c.gpa, &rest) catch c.die("bad argument", .{});
                if (rest.len != 0 or path.len == 0 or path[0] == '-') c.die("bad argument", .{});
                const argv = &[_][:0]const u8{try c.gpa.dupeZ(u8, path)};
                if (eq(service, "upload-archive")) {
                    var buf: [8192]u8 = undefined;
                    var input = std.Io.File.stdin().readerStreaming(c.io, &buf);
                    return @import("wire_archive.zig").upload(c, path, &input.interface);
                }
                return @import("cmd_transport.zig").run(c, service, argv);
            }
        }
        if (try custom(c, home, cmd)) |code| c.exit(code);
        c.die("unrecognized command '{s}'", .{cmd});
    }
    if (args.len != 0) return error.Usage;
    const dir = std.Io.Dir.cwd().openDir(c.io, t.fmt(c, "{s}/git-shell-commands", .{home}), .{}) catch c.die("Interactive git shell is not enabled.\nhint: ~/git-shell-commands should exist and have read and execute access.", .{});
    dir.close(c.io);
    if (try custom(c, home, "no-interactive-login")) |code| c.exit(code);
    _ = try custom(c, home, "help");
    var reader = std.Io.File.stdin().readerStreaming(c.io, try c.gpa.alloc(u8, 4 * 1024 * 1024));
    while (true) {
        try c.err.writeAll("git> ");
        try c.err.flush();
        const line = (reader.interface.takeDelimiter('\n') catch c.die("command too long", .{})) orelse break;
        if (eq(line, "exit") or eq(line, "quit") or eq(line, "bye")) break;
        if (line.len == 0) continue;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var sub = c.*;
        sub.gpa = arena.allocator();
        if (std.mem.indexOfScalar(u8, line, 0) != null or try custom(&sub, home, line) == null) try c.err.print("unrecognized command '{s}'\n", .{std.mem.sliceTo(line, ' ')});
    }
}
