const std = @import("std");
const main = @import("main.zig");
const Ctx = main.Ctx;
const refs = @import("refs.zig");
const mem = std.mem;
const Str = []const u8;
const Args = []const [:0]const u8;

fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return mem.startsWith(u8, a, b);
}

pub fn check(ctx: *Ctx, args: Args) !void {
    const usage = "git check-ref-format [--normalize] [<options>] <refname>\n   or: git check-ref-format --branch <branchname-shorthand>";
    if (args.len == 2 and eq(args[0], "--branch")) {
        const name = args[1];
        const full = try std.fmt.allocPrint(ctx.gpa, "refs/heads/{s}", .{name});
        if (eq(name, "HEAD") or starts(name, "-") or !refs.valid(full, false, false)) ctx.die("'{s}' is not a valid branch name", .{name});
        return ctx.out.print("{s}\n", .{name});
    }
    var one = false;
    var pattern = false;
    var normalize = false;
    var i: usize = 0;
    while (i < args.len and starts(args[i], "-")) : (i += 1) {
        const a = args[i];
        if (eq(a, "--allow-onelevel")) one = true else if (eq(a, "--no-allow-onelevel")) one = false else if (eq(a, "--refspec-pattern")) pattern = true else if (eq(a, "--normalize") or eq(a, "--print")) normalize = true else ctx.usage(usage);
    }
    if (i + 1 != args.len) ctx.usage(usage);
    var name: Str = args[i];
    if (normalize) {
        var buf: std.ArrayList(u8) = .empty;
        for (name) |c| {
            if (c == '/' and (buf.items.len == 0 or buf.items[buf.items.len - 1] == '/')) continue;
            try buf.append(ctx.gpa, c);
        }
        name = buf.items;
    }
    if (!refs.valid(name, one, pattern)) ctx.exit(1);
    if (normalize) try ctx.out.print("{s}\n", .{name});
}
