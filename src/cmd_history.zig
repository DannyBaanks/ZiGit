const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const refs = @import("refs.zig");
const hist = @import("history.zig");
const eq = hist.eq;
const starts = hist.starts;
const Args = []const [:0]const u8;

pub fn revParse(ctx: *Ctx, args: Args) !void {
    for (args) |arg| {
        if (hist.Set.special(arg)) break;
    } else return @import("cmd_refs.zig").revParse(ctx, args);
    var r = ctx.openRepo();
    var store = refs.Store{ .repo = &r };
    var set = hist.Set{ .store = &store, .err = ctx.err };
    var symbolic = false;
    var full = false;
    var verify = false;
    var quiet = false;
    for (args) |v| {
        if (eq(v, "--symbolic")) {
            symbolic = true;
            continue;
        }
        if (eq(v, "--symbolic-full-name")) {
            full = true;
            continue;
        }
        if (eq(v, "--verify")) {
            verify = true;
            continue;
        }
        if (eq(v, "--quiet") or eq(v, "-q")) {
            quiet = true;
            continue;
        }
        if (eq(v, "--end-of-options")) continue;
        if (starts(v, "-") and !hist.Set.special(v)) {
            try ctx.out.print("{s}\n", .{v});
            continue;
        }
        set.parse(v) catch {
            if (verify) {
                if (quiet) ctx.exit(128);
                ctx.die("Needed a single revision", .{});
            }
            try ctx.out.print("{s}\n", .{v});
            ctx.die("ambiguous argument '{s}': unknown revision or path not in the working tree.\nUse '--' to separate paths from revisions, like this:\n'git <command> [<revision>...] -- [<file>...]'", .{v});
        };
    }
    for (set.tips.items) |tip| {
        var buf: [64]u8 = undefined;
        const text = if (full) (store.lookup(tip.name) orelse continue).name else if (symbolic) tip.name else tip.id.hex(&buf);
        if (tip.negative) try ctx.out.writeByte('^');
        try ctx.out.print("{s}\n", .{text});
    }
    if (verify) {
        if (quiet) ctx.exit(128);
        ctx.die("Needed a single revision", .{});
    }
}

pub fn run(ctx: *Ctx, cmd: []const u8, args: Args) void {
    if (eq(cmd, "shortlog")) return @import("history_short.zig").run(ctx, args) catch |e| ctx.die("shortlog: {t}", .{e});
    if (eq(cmd, "describe") or eq(cmd, "name-rev")) return @import("history_names.zig").run(ctx, args, eq(cmd, "name-rev")) catch |e| ctx.die("{s}: {t}", .{ cmd, e });
    if (eq(cmd, "tag")) @import("history_tag.zig").run(ctx, args) catch |e| {
        if (e == error.Reported) ctx.exit(128);
        ctx.die("tag: {t}", .{e});
    };
}
