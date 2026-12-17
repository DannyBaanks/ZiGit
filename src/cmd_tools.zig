const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const eq = @import("history.zig").eq;
const Str = []const u8;
const Args = []const [:0]const u8;

pub fn handles(cmd: Str) bool {
    return eq(cmd, "filter-branch") or eq(cmd, "quiltimport") or eq(cmd, "sh-i18n--envsubst") or eq(cmd, "bugreport") or eq(cmd, "diagnose") or eq(cmd, "imap-send");
}

pub fn run(ctx: *Ctx, cmd: Str, args: Args) void {
    execute(ctx, cmd, args) catch |err| switch (err) {
        error.Refused => ctx.exit(1),
        error.Nothing => ctx.exit(2),
        error.Reported => ctx.exit(128),
        else => ctx.die("{s}: {t}", .{ cmd, err }),
    };
}

fn execute(ctx: *Ctx, cmd: Str, args: Args) !void {
    if (eq(cmd, "filter-branch")) return @import("tools_filter.zig").run(ctx, args);
    if (eq(cmd, "quiltimport")) return @import("tools_quilt.zig").run(ctx, args);
    if (eq(cmd, "sh-i18n--envsubst")) return subst(ctx, args);
    if (eq(cmd, "bugreport") or eq(cmd, "diagnose")) return @import("tools_report.zig").run(ctx, cmd, args);
    if (eq(cmd, "imap-send")) return @import("tools_imap.zig").run(ctx, args);
    unreachable;
}

// Recognize only $NAME and ${NAME}. Keep unsupported shell syntax literal.
const Variable = struct {
    name: Str,
    end: usize,
    fn parse(text: Str, start: usize) ?Variable {
        var i = start + 1;
        const brace = i < text.len and text[i] == '{';
        if (brace) i += 1;
        if (i >= text.len or (!std.ascii.isAlphabetic(text[i]) and text[i] != '_')) return null;
        const begin = i;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
        if (brace and (i >= text.len or text[i] != '}')) return null;
        return .{ .name = text[begin..i], .end = i + @as(usize, @intFromBool(brace)) };
    }
};
fn subst(c: *Ctx, args: Args) !void {
    if (args.len == 0) return c.err.writeAll("error: we won't substitute all variables on stdin for you\n");
    if (args.len > 2) return c.err.writeAll("error: too many arguments\n");
    if (args.len == 2 and !eq(args[0], "--variables")) return c.err.writeAll("error: first argument must be --variables when two are given\n");
    var allowed: std.StringHashMapUnmanaged(void) = .empty;
    const format = args[args.len - 1];
    var i: usize = 0;
    while (i < format.len) : (i += 1) {
        if (format[i] != '$') continue;
        const v = Variable.parse(format, i) orelse continue;
        if (args.len == 2) try c.out.print("{s}\n", .{v.name}) else try allowed.put(c.gpa, v.name, {});
        i = v.end - 1;
    }
    if (args.len == 2) return;
    const input = c.readStdin();
    var begin: usize = 0;
    i = 0;
    while (i < input.len) : (i += 1) {
        if (input[i] != '$') continue;
        const v = Variable.parse(input, i) orelse continue;
        if (!allowed.contains(v.name)) continue;
        try c.out.writeAll(input[begin..i]);
        try c.out.writeAll(c.env.get(v.name) orelse "");
        begin = v.end;
        i = v.end - 1;
    }
    try c.out.writeAll(input[begin..]);
}
