const std = @import("std");
const attr = @import("attr.zig");
const ci = @import("cmd_index.zig");
const State = ci.State;
const main = @import("main.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = @import("worktree.zig").eq;
const starts = @import("worktree.zig").starts;

pub fn run(ctx: *main.Ctx, args: Args) void {
    check(ctx, args) catch |err| switch (err) {
        error.Reported => ctx.exit(128),
        error.Usage => ctx.usage("git check-attr [--source <tree-ish>] [-a | --all | <attr>...] [--] <pathname>..."),
        else => ctx.die("check-attr: {t}", .{err}),
    };
}

fn state(ctx: *main.Ctx, r: *@import("repo.zig").Repo) !State {
    const a = ctx.gpa;
    var s = try ci.initState(ctx, r, try std.process.currentPathAlloc(ctx.io, a));
    s.cfg = try @import("cmd_config.zig").read(ctx, r);
    const file = ctx.env.get("GIT_INDEX_FILE") orelse try std.fs.path.join(a, &.{ r.path, "index" });
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, file, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return s,
        else => return err,
    };
    s.idx = try @import("index.zig").Index.decode(a, r.algo, data, ctx.err);
    return s;
}

fn check(ctx: *main.Ctx, args: Args) !void {
    var all = false;
    var stdin = false;
    var nul = false;
    var cached = false;
    var source: ?Str = null;
    var split: ?usize = null;
    var words: std.ArrayList(Str) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (split != null or !starts(arg, "-")) {
            try words.append(ctx.gpa, arg);
        } else if (eq(arg, "--")) {
            split = words.items.len;
        } else if (eq(arg, "--all") or eq(arg, "-a")) {
            all = true;
        } else if (eq(arg, "--stdin")) {
            stdin = true;
        } else if (eq(arg, "--cached")) {
            cached = true;
        } else if (eq(arg, "-z")) {
            nul = true;
        } else if (eq(arg, "-az") or eq(arg, "-za")) {
            nul = true;
            all = true;
        } else if (starts(arg, "--source=")) {
            source = arg[9..];
        } else if (eq(arg, "--source")) {
            i += 1;
            if (i == args.len) return error.Usage;
            source = args[i];
        } else return error.Usage;
    }
    const count = split orelse if (all) 0 else if (stdin) words.items.len else @min(1, words.items.len);
    if ((count == 0) != all or (words.items.len == count) != stdin) return error.Usage;
    const names = words.items[0..count];
    for (names) |name| if (!attr.valid(name)) {
        try ctx.err.print("error: {s}: not a valid attribute name\n", .{name});
        ctx.exit(255);
    };
    var r = ctx.openRepo();
    var s = try state(ctx, &r);
    s.attrs = try attr.Store.init(&s, if (cached) .cached else .normal, source);
    if (stdin) {
        var buf: [65536]u8 = undefined;
        var input = std.Io.File.stdin().readerStreaming(ctx.io, &buf);
        while (try input.interface.takeDelimiter(if (nul) 0 else '\n')) |line| {
            const path = if (nul) line else ci.unquote(ctx.gpa, line) catch return s.fatal("line is badly quoted", .{});
            try show(&s, path, names, nul);
            try ctx.out.flush();
        }
    } else for (words.items[count..]) |path| try show(&s, path, names, nul);
}

fn show(s: *State, path: Str, names: []const Str, nul: bool) !void {
    const attrs = try attr.lookup(s, try s.normalize(path));
    const w = s.ctx.out;
    for (if (names.len == 0) attrs.names.keys() else names) |name| {
        const v = attrs.get(name);
        if (names.len == 0 and v == .unspecified) continue;
        if (nul) {
            try w.print("{s}\x00{s}\x00{s}\x00", .{ path, name, v.string() });
        } else {
            try ci.quoted(w, path, ci.enabled(s.cfg.get("core", "quotepath"), true));
            try w.print(": {s}: {s}\n", .{ name, v.string() });
        }
    }
}
