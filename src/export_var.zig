const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const repo = @import("repo.zig");
const eq = @import("transport.zig").eq;
const fmt = @import("transport.zig").fmt;
const boolean = @import("refs.zig").boolean;
const Str = []const u8;

pub fn run(c: *Ctx, args: []const [:0]const u8) !void {
    const usage = "git var (-l | <variable>)";
    if (args.len != 1) c.usage(usage);
    const key = args[0];
    const list = eq(key, "-l");
    var failure: repo.OpenFailure = .{};
    var local: ?repo.Repo = repo.open(c.io, c.gpa, c.env, &failure) catch |err| if (err == error.NotARepository) null else return err;
    defer if (local) |*r| r.deinit();
    const cfg = try @import("cmd_config.zig").read(c, if (local) |*r| r else null);
    if (list) for (cfg.entries.items) |e| {
        if (e.implicit) try c.out.print("{s}\n", .{e.name}) else try c.out.print("{s}={s}\n", .{ e.name, e.value });
    };
    inline for (.{ "COMMITTER", "AUTHOR" }) |who| {
        const name = "GIT_" ++ who ++ "_IDENT";
        if (list or eq(key, name)) {
            const id = (try @import("commit_ident.zig").resolveMode(c, &cfg, who, null, null, !list)).ident;
            if (list) try c.out.writeAll(name ++ "=");
            try c.out.print("{s} <{s}> {s}\n", .{ id.name, id.email, id.date });
            if (!list) return;
        }
    }
    const env = c.env;
    const dumb = eq(env.get("TERM") orelse "dumb", "dumb");
    const visual: ?Str = if (dumb) null else env.get("VISUAL");
    const editor: ?Str = env.get("GIT_EDITOR") orelse cfg.get("core", "editor") orelse visual orelse env.get("EDITOR") orelse if (dumb) null else @as(Str, "editor");
    const pager = env.get("GIT_PAGER") orelse cfg.get("core", "pager") orelse env.get("PAGER") orelse "pager";
    const home = env.get("HOME");
    const base = env.get("XDG_CONFIG_HOME") orelse "";
    const xdg: ?Str = if (base.len > 0) base else if (home) |h| fmt(c, "{s}/.config", .{h}) else null;
    const global = env.get("GIT_CONFIG_GLOBAL");
    const fields = [_]struct { Str, ?Str }{
        .{ "GIT_EDITOR", editor },
        .{ "GIT_SEQUENCE_EDITOR", env.get("GIT_SEQUENCE_EDITOR") orelse cfg.get("sequence", "editor") orelse editor },
        .{ "GIT_PAGER", if (pager.len == 0) "cat" else pager },
        .{ "GIT_DEFAULT_BRANCH", env.get("GIT_TEST_DEFAULT_INITIAL_BRANCH_NAME") orelse cfg.get("init", "defaultBranch") orelse "master" },
        .{ "GIT_SHELL_PATH", "/bin/sh" },
        .{ "GIT_ATTR_SYSTEM", if (boolean(env.get("GIT_ATTR_NOSYSTEM"), false)) null else "/etc/gitattributes" },
        .{ "GIT_ATTR_GLOBAL", if (xdg) |x| fmt(c, "{s}/git/attributes", .{x}) else null },
        .{ "GIT_CONFIG_SYSTEM", if (boolean(env.get("GIT_CONFIG_NOSYSTEM"), false)) null else env.get("GIT_CONFIG_SYSTEM") orelse "/etc/gitconfig" },
        .{ "GIT_CONFIG_GLOBAL", global orelse if (xdg) |x| fmt(c, "{s}/git/config", .{x}) else null },
        .{ "GIT_CONFIG_GLOBAL", if (global == null and home != null) fmt(c, "{s}/.gitconfig", .{home.?}) else null },
    };
    var known = false;
    var printed = false;
    for (fields) |entry| {
        if (!list and !eq(entry[0], key)) continue;
        known = true;
        const value = entry[1] orelse continue;
        if (list) try c.out.print("{s}=", .{entry[0]});
        try c.out.print("{s}\n", .{value});
        printed = true;
    }
    if (!known) c.usage(usage);
    if (!printed) return error.Rejected;
}
