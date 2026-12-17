const std = @import("std");
const refs = @import("refs.zig");
const Ctx = @import("main.zig").Ctx;
const t = @import("transport.zig");
const fmt = t.fmt;
const eq = t.eq;
const starts = t.starts;
const Str = []const u8;
const Word = [:0]const u8;
const Args = []const Word;
const track = @import("remote_config.zig").track;

// Leave unrelated invocations with the original checkout and push parsers.
pub fn handles(cmd: Str, args: Args) bool {
    for (args) |arg| {
        if (eq(arg, "--")) break;
        if (eq(cmd, "branch") and (eq(arg, "-u") or eq(arg, "--set-upstream-to") or starts(arg, "--set-upstream-to="))) return true;
        if (eq(cmd, "checkout") and (eq(arg, "-t") or eq(arg, "--track"))) return true;
        if (eq(cmd, "push") and (eq(arg, "-u") or eq(arg, "--set-upstream"))) return true;
    }
    return false;
}
pub fn run(c: *Ctx, cmd: Str, args: Args) void {
    execute(c, cmd, args) catch |e| c.die("{s}: {t}", .{ cmd, e });
}
fn execute(c: *Ctx, cmd: Str, args: Args) !void {
    const a = c.gpa;
    var r = c.openRepo();
    defer r.deinit();
    var s: refs.Store = .{ .repo = &r };
    const head = try s.follow("HEAD");
    const current = if (starts(head.name, "refs/heads/")) head.name[11..] else "";
    const push = eq(cmd, "push");
    const checkout = eq(cmd, "checkout");
    var forwarded: std.ArrayList(Word) = .empty;
    var pos: std.ArrayList(Word) = .empty;
    var upstream: ?Str = null;
    var branch: ?Str = null;
    var quiet = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (push and (eq(arg, "-u") or eq(arg, "--set-upstream"))) continue;
        if (checkout and (eq(arg, "-t") or eq(arg, "--track"))) continue;
        if (eq(cmd, "branch")) {
            if (eq(arg, "--set-upstream-to") or eq(arg, "-u")) {
                i += 1;
                if (i >= args.len) c.usage("git branch -u <upstream> [<branch>]");
                upstream = args[i];
                continue;
            }
            if (starts(arg, "--set-upstream-to=")) {
                upstream = arg["--set-upstream-to=".len..];
                continue;
            }
        }
        try forwarded.append(a, arg);
        if (checkout and eq(arg, "-b")) {
            i += 1;
            if (i >= args.len) c.usage("git checkout -b <branch> --track <upstream>");
            branch = args[i];
            try forwarded.append(a, args[i]);
            continue;
        }
        if (eq(arg, "-q") or eq(arg, "--quiet")) quiet = true else if (!starts(arg, "-")) try pos.append(a, arg) else if (!push or (!eq(arg, "-f") and !eq(arg, "--force"))) c.usage("git <command> [<options>]");
    }
    const p = pos.items;
    if (push) {
        if (p.len != 2) c.usage("git push -u <remote> <branch>");
        const raw = std.mem.trimStart(u8, p[1], "+");
        const src = std.mem.sliceTo(raw, ':');
        const match = s.lookup(if (eq(src, "HEAD")) head.name else src) orelse c.die("invalid branch name: '{s}'", .{src});
        if (!starts(match.name, "refs/heads/")) c.die("not a branch: {s}", .{src});
        const dst = if (raw.len > src.len) raw[src.len + 1 ..] else match.name;
        const full = if (starts(dst, "refs/")) dst else fmt(c, "refs/heads/{s}", .{dst});
        if (!starts(full, "refs/heads/") or !refs.valid(full, false, false)) c.die("not a branch: {s}", .{dst});
        @import("cmd_transport.zig").run(c, "push", forwarded.items);
        return track(c, &r, match.name[11..], p[0], full, quiet);
    }
    if (p.len > 1) c.usage("git branch -u <upstream> [<branch>]");
    if (checkout) {
        if (p.len != 1) c.usage("git checkout -b <branch> --track <upstream>");
        upstream = p[0];
        if (branch == null) {
            const short = std.fs.path.basename(p[0]);
            branch = short;
            try forwarded.insertSlice(a, 0, &.{ "-b", try a.dupeZ(u8, short) });
        }
    } else {
        branch = if (p.len == 1) p[0] else current;
        const full = fmt(c, "refs/heads/{s}", .{branch.?});
        if (!refs.valid(full, false, false) or (try s.raw(full)).oid == null) c.die("branch '{s}' does not exist", .{branch.?});
    }
    const target = upstream orelse c.usage("git branch -u <upstream> [<branch>]");
    const m = s.lookup(target) orelse {
        try c.err.print("fatal: the requested upstream branch '{s}' does not exist\n", .{target});
        const cfg = try @import("cmd_config.zig").read(c, &r);
        if (refs.boolean(cfg.get("advice", "setupstreamfailure"), true)) try c.err.writeAll("hint: \nhint: If you are planning on basing your work on an upstream\nhint: branch that already exists at the remote, you may need to\nhint: run \"git fetch\" to retrieve it.\nhint: \nhint: If you are planning to push out a new local branch that\nhint: will track its remote counterpart, you may want to use\nhint: \"git push -u\" to set the upstream config as you push.\nhint: Disable this message with \"git config advice.setUpstreamFailure false\"\n");
        c.exit(128);
    };
    var remote: Str = ".";
    var merge = m.name;
    if (starts(m.name, "refs/remotes/")) {
        const path = m.name[13..];
        const slash = std.mem.indexOfScalar(u8, path, '/') orelse return error.InvalidRemote;
        remote = path[0..slash];
        merge = fmt(c, "refs/heads/{s}", .{path[slash + 1 ..]});
    } else if (!starts(m.name, "refs/heads/")) c.die("cannot set up tracking information; starting point '{s}' is not a branch", .{target});
    if (checkout) {
        const cwd = try std.process.currentPathAlloc(c.io, a);
        var state = try @import("cmd_index.zig").initState(c, &r, cwd);
        @import("cmd_checkout.zig").execute(&state, "checkout", forwarded.items, cwd) catch |e| switch (e) {
            error.Reported => c.exit(128),
            error.Refused => c.exit(1),
            error.Usage => c.exit(129),
            else => return e,
        };
        if (state.code != 0) c.exit(state.code);
    }
    if (eq(remote, ".") and eq(branch.?, merge[11..])) return c.err.print("warning: not setting branch '{s}' as its own upstream\n", .{branch.?});
    try track(c, &r, branch.?, remote, merge, quiet);
}
