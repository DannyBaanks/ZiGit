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
    var hidden = false;
    var expanded = false;
    var width: usize = 64;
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
        if (starts(v, "--exclude-hidden=")) {
            if (hidden) ctx.die("--exclude-hidden= passed more than once", .{});
            hidden = true;
            const section = v[17..];
            if (!eq(section, "fetch") and !eq(section, "receive") and !eq(section, "uploadpack")) ctx.die("unsupported section for hidden refs: {s}", .{section});
            const cfg = try @import("cmd_config.zig").read(ctx, &r);
            for ([_][]const u8{ "transfer", section }) |key| if (cfg.get(key, "hideRefs")) |value| {
                const prefix = std.mem.trimEnd(u8, value, "/");
                try set.parse(store.fmt("--exclude={s}", .{prefix}));
                try set.parse(store.fmt("--exclude={s}/*", .{prefix}));
            };
            continue;
        }
        if (hidden and hist.Set.selector(v)) {
            if (!eq(v, "--all") and !starts(v, "--glob=")) {
                try ctx.err.print("error: --exclude-hidden cannot be used together with {s}\n", .{std.mem.sliceTo(v, '=')});
                ctx.exit(1);
            }
            hidden = false;
        }
        if (eq(v, "--short") or starts(v, "--short=")) {
            width = if (v.len == 7) 7 else std.fmt.parseInt(usize, v[8..], 10) catch 4;
            verify = true;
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
        if (hist.Set.special(v) and !starts(v, "^") and !eq(v, "--not")) expanded = true;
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
        const text = if (full) (store.lookup(tip.name) orelse continue).name else if (symbolic) tip.name else refs.abbrev(&r, tip.id, width, &buf);
        if (tip.negative) try ctx.out.writeByte('^');
        try ctx.out.print("{s}\n", .{text});
    }
    if (verify and (expanded or set.tips.items.len != 1)) {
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
