//! Single-head pull. Fetch publishes FETCH_HEAD before merge/rebase reopens
//! the repository, so the pack cache cannot retain a pre-fetch snapshot.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const refs = @import("refs.zig");
const cfg_mod = @import("config.zig");
const bases = @import("merge_base.zig");
const t = @import("transport.zig");
const fmt = t.fmt;
const eq = t.eq;
const starts = t.starts;
const Str = []const u8;
const Word = [:0]const u8;
const Args = []const Word;
const Words = std.ArrayList(Word);
const usage = "git pull [<options>] [<repository> [<refspec>...]]";
const advice =
    "hint: You have divergent branches and need to specify how to reconcile them.\n" ++
    "hint: You can do so by running one of the following commands sometime before\n" ++
    "hint: your next pull:\nhint: \n" ++
    "hint:   git config pull.rebase false  # merge\n" ++
    "hint:   git config pull.rebase true   # rebase\n" ++
    "hint:   git config pull.ff only       # fast-forward only\nhint: \n" ++
    "hint: You can replace \"git config\" with \"git config --global\" to set a default\n" ++
    "hint: preference for all repositories. You can also pass --rebase, --no-rebase,\n" ++
    "hint: or --ff-only on the command line to override the configured default per\n" ++
    "hint: invocation.\n";
fn boolean(c: *Ctx, k: Str, v: Str) bool {
    return cfg_mod.boolWord(v) orelse if (eq(v, "1")) true else if (eq(v, "0")) false else c.die("invalid value for '{s}': '{s}'", .{ k, v });
}
pub fn run(c: *Ctx, args: Args) void {
    execute(c, args) catch |e| switch (e) {
        error.Reported => c.exit(128),
        else => c.die("pull: {t}", .{e}),
    };
}
fn execute(c: *Ctx, args: Args) !void {
    const a = c.gpa;
    var repo = c.openRepo();
    defer repo.deinit();
    var store: refs.Store = .{ .repo = &repo };
    const h = try store.follow("HEAD");
    const index_path = c.env.get("GIT_INDEX_FILE") orelse fmt(c, "{s}/index", .{repo.path});
    const data = std.Io.Dir.cwd().readFileAlloc(c.io, index_path, a, .unlimited) catch |e| if (e == error.FileNotFound) null else return e;
    if (data) |raw| {
        const idx = try @import("index.zig").Index.decode(a, repo.algo, raw, c.err);
        for (idx.entries.items) |entry| if (entry.stage != 0) {
            try c.err.writeAll("error: Pulling is not possible because you have unmerged files.\n");
            c.die("Exiting because of an unresolved conflict.", .{});
        };
    }
    if ((try store.raw("MERGE_HEAD")).oid != null) c.die("You have not concluded your merge (MERGE_HEAD exists).", .{});
    const branch = if (starts(h.name, "refs/heads/")) h.name[11..] else "HEAD";
    const sec = fmt(c, "branch.{s}", .{branch});
    const cfg = try @import("cmd_config.zig").read(c, &repo);
    var ff: ?Word = null;
    var rebase: ?bool = null;
    var quiet = false;
    var fetch: Words = .empty;
    var merge: Words = .empty;
    var pos: Words = .empty;
    var options = true;
    for (args) |arg| {
        if (!options or !starts(arg, "-")) {
            try pos.append(a, arg);
            continue;
        }
        if (eq(arg, "--")) {
            options = false;
            continue;
        }
        if (eq(arg, "--rebase") or eq(arg, "-r") or eq(arg, "--rebase=true")) rebase = true else if (eq(arg, "--no-rebase") or eq(arg, "--rebase=false")) rebase = false else if (eq(arg, "--ff") or eq(arg, "--ff-only") or eq(arg, "--no-ff")) ff = arg else if (eq(arg, "-q") or eq(arg, "--quiet")) quiet = true else if (eq(arg, "-v") or eq(arg, "--verbose")) quiet = false else if (eq(arg, "-f") or eq(arg, "--force") or eq(arg, "--tags") or eq(arg, "--no-tags") or eq(arg, "--prune")) try fetch.append(a, arg) else if (eq(arg, "--no-edit") or eq(arg, "--no-commit") or eq(arg, "--commit") or eq(arg, "--allow-unrelated-histories") or eq(arg, "--stat") or eq(arg, "--no-stat") or eq(arg, "--squash")) try merge.append(a, arg) else {
            try c.err.print("error: unknown option `{s}'\n", .{std.mem.trimStart(u8, arg, "-")});
            c.usage(usage);
        }
    }
    if (ff == null) if (cfg.get("pull", "ff")) |v| {
        ff = if (eq(v, "only")) if (rebase != null) "--ff" else "--ff-only" else if (boolean(c, "pull.ff", v)) "--ff" else "--no-ff";
    };
    if (rebase == null) if (cfg.get(sec, "rebase") orelse cfg.get("pull", "rebase")) |v| {
        rebase = boolean(c, "pull.rebase", v);
    };
    const remote = if (pos.items.len > 0) pos.items[0] else try a.dupeZ(u8, cfg.get(sec, "remote") orelse "origin");
    const upstream = cfg.get(sec, "merge");
    if (pos.items.len == 0 and eq(h.name, "HEAD")) {
        try c.err.writeAll("You are not currently on a branch.\nPlease specify which branch you want to merge with.\nSee git-pull(1) for details.\n\n    git pull <remote> <branch>\n\n");
        c.exit(1);
    }
    if (pos.items.len == 0 and upstream == null) {
        try c.err.print("There is no tracking information for the current branch.\nPlease specify which branch you want to {s} with.\nSee git-pull(1) for details.\n\n    git pull <remote> <branch>\n\nIf you wish to set tracking information for this branch you can do so with:\n\n    git branch --set-upstream-to={s}/<branch> {s}\n\n", .{ if (rebase orelse false) @as(Str, "rebase") else "merge", remote, branch });
        c.exit(1);
    }
    if (quiet) try fetch.append(a, "-q");
    try fetch.append(a, remote);
    if (pos.items.len > 2) {
        try fetch.appendSlice(a, pos.items[1..]);
    } else if (pos.items.len == 2) {
        var source = pos.items[1];
        if (h.value.oid == null and std.mem.endsWith(u8, source, fmt(c, ":{s}", .{branch}))) source = try a.dupeZ(u8, std.mem.sliceTo(source, ':'));
        try fetch.append(a, source);
    } else if (upstream) |ref| {
        const pattern = cfg.get(fmt(c, "remote.{s}", .{remote}), "fetch") orelse "";
        if (eq(remote, ".") and (try store.raw(ref)).oid == null) {
            var tx = try @import("cmd_refs.zig").transaction(c, &repo, "fetch", false);
            {
                defer tx.deinit();
                try tx.stageFetchHead("");
                try tx.commitAtomic();
            }
            try c.err.print("Your configuration specifies to merge with the ref '{s}'\nfrom the remote, but no such ref was fetched.\n", .{ref});
            c.exit(1);
        }
        if (eq(remote, ".") or (eq(cfg.get(sec, "remote") orelse "", remote) and std.mem.indexOfScalar(u8, pattern, '*') == null))
            try fetch.append(a, try a.dupeZ(u8, ref));
    }
    @import("cmd_transport.zig").run(c, "fetch", fetch.items);
    if (pos.items.len > 2 and (rebase orelse false)) c.die("Cannot rebase onto multiple branches.", .{});
    if (pos.items.len > 2) c.die("Cannot merge multiple branches into a single head.", .{});
    var fresh = c.openRepo();
    defer fresh.deinit();
    const record = try fresh.dir.readFileAlloc(c.io, "FETCH_HEAD", a, .limited(16 << 20));
    const line = std.mem.sliceTo(record, '\n');
    const fields = std.mem.indexOf(u8, line, "\t\t") orelse {
        if (pos.items.len == 1 and !eq(remote, cfg.get(sec, "remote") orelse "origin")) {
            try c.err.print("You asked to pull from the remote '{s}', but did not specify\na branch. Because this is not the default configured remote\nfor your current branch, you must specify a branch on the command line.\n", .{remote});
            c.exit(1);
        }
        if (upstream) |ref| try c.err.print("Your configuration specifies to merge with the ref '{s}'\nfrom the remote, but no such ref was fetched.\n", .{ref}) else try c.err.writeAll("There are no candidates for merging among the refs that you just fetched.\n");
        c.exit(1);
    };
    const tip = try bases.resolve(&fresh, "FETCH_HEAD");
    var forward = true;
    var ahead = false;
    if (h.value.oid) |id| {
        const common = try bases.bases(&fresh, &.{ id, tip }, .normal);
        forward = common.len == 1 and common[0].eql(id);
        ahead = common.len == 1 and common[0].eql(tip);
        // Pull refuses a divergent ff-only before merge stages ORIG_HEAD.
        if (!forward and !ahead and eq(ff orelse "", "--ff-only")) {
            if (refs.boolean(cfg.get("advice", "diverging"), true)) try c.err.writeAll(@import("cmd_merge.zig").diverging_hint);
            c.die("Not possible to fast-forward, aborting.", .{});
        }
        if (!forward and !ahead and rebase == null and ff == null) {
            try c.err.writeAll(advice);
            c.die("Need to specify how to reconcile divergent branches.", .{});
        }
    }
    var env = try c.env.clone(a);
    if (!env.contains("GIT_REFLOG_ACTION")) try env.put("GIT_REFLOG_ACTION", if (args.len == 0) "pull" else fmt(c, "pull {s}", .{try std.mem.join(a, " ", args)}));
    var context = c.*;
    context.env = &env;
    const integrate = @import("cmd_merge.zig").run;
    if (quiet) try merge.append(a, "-q");
    if ((rebase orelse false) and !eq(ff orelse "", "--ff-only") and !forward) {
        const id = try a.dupeZ(u8, t.hex(c, tip));
        return integrate(&context, "rebase", if (quiet) &.{ "-q", id } else &.{id});
    }
    if (ff) |flag| try merge.append(a, flag);
    if (!ahead and (!forward or eq(ff orelse "", "--no-ff"))) {
        var desc = line[fields + 2 ..];
        if (std.mem.endsWith(u8, desc, " of .")) desc = desc[0 .. desc.len - 5];
        const suffix = if (eq(branch, "main") or eq(branch, "master")) "" else fmt(c, " into {s}", .{branch});
        try merge.appendSlice(a, &.{ "-m", try std.fmt.allocPrintSentinel(a, "Merge {s}{s}", .{ desc, suffix }, 0) });
    }
    try merge.append(a, "FETCH_HEAD");
    integrate(&context, "merge", merge.items);
}
