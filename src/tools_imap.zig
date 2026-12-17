//! Only an explicitly configured, preauthenticated pipe. No sockets, host
//! fallback, credentials or interactive authentication.
const std = @import("std");
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const repo = @import("repo.zig");
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const fail = @import("tools.zig").fail;
const Str = []const u8;
const usage = "git imap-send [-v] [-q] [--[no-]curl] < <mbox>\n\n    -v, --[no-]verbose    be more verbose\n    -q, --[no-]quiet      be more quiet\n    --[no-]curl           use libcurl to communicate with the IMAP server\n";

const Session = struct {
    c: *Ctx,
    input: *std.Io.Reader,
    output: *std.Io.Writer,
    tag: usize = 0,
    plus: bool = false,
    fn line(s: *Session) !Str {
        const text = try s.input.takeDelimiter('\n') orelse return error.NoResponse;
        return mem.trimEnd(u8, text, "\r");
    }
    fn send(s: *Session, comptime format: Str, args: anytype) !void {
        s.tag += 1;
        try s.output.print("{d} ", .{s.tag});
        try s.output.print(format ++ "\r\n", args);
        try s.output.flush();
    }
    fn reply(s: *Session) !void {
        while (true) {
            const text = try s.line();
            if (starts(text, "* ")) {
                if (mem.indexOf(u8, text, "LITERAL+") != null) s.plus = true;
                continue;
            }
            var parts = mem.tokenizeScalar(u8, text, ' ');
            const tag = try std.fmt.parseInt(usize, parts.next() orelse return error.BadReply, 10);
            if (tag != s.tag or !eq(parts.next() orelse "", "OK")) return fail(s.c, "IMAP error: {s}", .{text});
            return;
        }
    }
    fn append(s: *Session, folder: Str, mail: Str) !void {
        const data = try mem.replaceOwned(u8, s.c.gpa, mail, "\n", "\r\n");
        try s.send("APPEND \"{s}\" {{{d}{s}}}", .{ folder, data.len, if (s.plus) "+" else "" });
        if (!s.plus and !starts(try s.line(), "+")) return error.BadReply;
        try s.output.writeAll(data);
        try s.output.writeAll("\r\n");
        try s.output.flush();
        try s.reply();
    }
};
pub fn run(c: *Ctx, args: []const [:0]const u8) !void {
    var quiet = false;
    var no_curl = false;
    for (args) |arg| {
        if (eq(arg, "-q") or eq(arg, "--quiet")) quiet = true else if (eq(arg, "--no-curl")) no_curl = true else if (eq(arg, "--curl")) no_curl = false else if (!eq(arg, "-v") and !eq(arg, "--verbose")) {
            try c.err.print("error: unknown option `{s}'\n", .{mem.trimStart(u8, arg, "-")});
            c.usage(usage);
        }
    }
    if (no_curl) try c.err.writeAll("warning: --no-curl not supported in this build\n");
    var failure: repo.OpenFailure = .{};
    var local: ?repo.Repo = repo.open(c.io, c.gpa, c.env, &failure) catch |err| if (err == error.NotARepository) null else return err;
    defer if (local) |*r| r.deinit();
    const cfg = try @import("cmd_config.zig").read(c, if (local) |*r| r else null);
    const folder = cfg.get("imap", "folder") orelse return fail(c, "no imap store specified", .{});
    const command = cfg.get("imap", "tunnel");
    if (command == null and cfg.get("imap", "host") == null) return fail(c, "no imap host specified", .{});
    const raw = c.readStdin();
    if (raw.len == 0) return fail(c, "nothing to send", .{});
    const messages = (@import("patch_mail.zig").Split{}).messages(c, raw) catch return fail(c, "no messages to send", .{});
    if (messages.len == 0) return fail(c, "no messages to send", .{});
    const tunnel = command orelse return fail(c, "only imap.tunnel is supported", .{});
    if (mem.indexOfAny(u8, folder, "\r\n") != null) return error.InvalidFolder;
    const escaped = try mem.replaceOwned(u8, c.gpa, try mem.replaceOwned(u8, c.gpa, folder, "\\", "\\\\"), "\"", "\\\"");
    var child = try std.process.spawn(c.io, .{ .argv = &.{ "sh", "-c", tunnel }, .stdin = .pipe, .stdout = .pipe, .environ_map = c.env });
    defer child.kill(c.io);
    if (!quiet) try c.out.print("Starting tunnel '{s}'... ok\n", .{tunnel});
    var inbuf: [8192]u8 = undefined;
    var outbuf: [8192]u8 = undefined;
    var input = child.stdout.?.readerStreaming(c.io, &inbuf);
    var output = child.stdin.?.writerStreaming(c.io, &outbuf);
    var s = Session{ .c = c, .input = &input.interface, .output = &output.interface };
    const greeting = s.line() catch return fail(c, "read: unexpected EOF\nIMAP error: no greeting response\nfailed to open store", .{});
    if (!starts(greeting, "* PREAUTH ")) return fail(c, "IMAP error: preauthenticated tunnel required\nfailed to open store", .{});
    s.plus = mem.indexOf(u8, greeting, "LITERAL+") != null;
    if (mem.indexOf(u8, greeting, "[CAPABILITY ") == null) {
        try s.send("CAPABILITY", .{});
        try s.reply();
    }
    try s.send("EXAMINE \"{s}\"", .{escaped});
    try s.reply();
    try c.err.print("sending {d} message{s}\n", .{ messages.len, if (messages.len == 1) "" else "s" });
    for (0..messages.len + 1) |i| {
        try c.err.print(" {d:>3}% ({d}/{d}) done\r", .{ i * 100 / messages.len, i, messages.len });
        if (i == messages.len) break;
        const m = messages[i];
        const start = mem.indexOfScalar(u8, m, '\n') orelse return error.BadMailbox;
        try s.append(escaped, m[start + 1 ..]);
    }
    try c.err.writeByte('\n');
    try s.send("LOGOUT", .{});
    s.reply() catch {};
}
