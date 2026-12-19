const std = @import("std");
const ci = @import("cmd_index.zig");
const refs = @import("refs.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const Ctx = @import("main.zig").Ctx;
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
pub fn handles(cmd: Str, args: Args) bool {
    if (eq(cmd, "merge-tree")) return true;
    if (eq(cmd, "read-tree") and @import("cmd_checkout.zig").mergeArgs(args)) {
        var n: usize = 0;
        for (args) |arg| if (!std.mem.startsWith(u8, arg, "-")) {
            n += 1;
        };
        return n == 3;
    }
    return @import("merge_commands.zig").handles(cmd) or eq(cmd, "merge") or eq(cmd, "cherry-pick") or eq(cmd, "revert") or eq(cmd, "rebase");
}
pub fn run(ctx: *Ctx, cmd: Str, args: Args) void {
    var r = ctx.openRepo();
    const cwd = std.process.currentPathAlloc(ctx.io, ctx.gpa) catch ctx.die("cannot get cwd", .{});
    var s = ci.initState(ctx, &r, cwd) catch |e| ctx.die("{t}", .{e});
    s.cfg = @import("cmd_config.zig").read(ctx, &r) catch |e| ctx.die("{t}", .{e});
    execute(&s, cmd, args) catch |e| switch (e) {
        error.Reported => ctx.exit(128),
        error.Refused => ctx.exit(1),
        error.Usage => ctx.exit(129),
        else => ctx.die("{s}: {t}", .{ cmd, e }),
    };
    ctx.exit(s.code);
}
fn execute(s: *ci.State, cmd: Str, args: Args) !void {
    if (eq(cmd, "merge-tree")) return @import("merge_commands.zig").writeTree(s, args);
    if (refs.boolean(s.cfg.get("core", "bare"), false) and s.ctx.env.get("GIT_WORK_TREE") == null and !eq(cmd, "read-tree")) return s.fatal("this operation must be run in a work tree", .{});
    if (eq(cmd, "read-tree")) return @import("merge_tree.zig").read(s, args);
    if (@import("merge_commands.zig").handles(cmd)) return @import("merge_commands.zig").run(s, cmd, args);
    if (eq(cmd, "merge")) return merge(s, args);
    if (eq(cmd, "rebase")) return @import("sequencer_rebase.zig").run(s, args);
    return @import("sequencer.zig").run(s, cmd, args);
}
const m = @import("merge.zig");
const base = @import("merge_base.zig");
const Batch = @import("merge_store.zig").Batch;
const branch = @import("checkout_branch.zig");
const fmt = branch.fmt;
const Oid = @import("object.zig").Oid;
const State = ci.State;
const log = @import("log.zig");
const files = &[_]Str{ "MERGE_HEAD", "MERGE_MODE", "MERGE_MSG", "AUTO_MERGE" };
fn resumeMerge(s: *State, abort: bool) !void {
    var b = try Batch.begin(s);
    defer b.deinit();
    const other = try m.read(s, "MERGE_HEAD") orelse return s.fatal("There is no merge to {s} (MERGE_HEAD missing).", .{if (abort) "abort" else "continue"});
    const head = try base.resolve(s.repo, "HEAD");
    try m.clear(&b, files);
    if (abort) {
        try b.state("MERGE_RR", null);
        try m.replace(&b, try m.tree(s, head), true);
        return b.finish("reset: moving to HEAD", &.{.{ .name = "HEAD", .old = head, .new = head }});
    }
    try m.resolved(s);
    const msg = try m.cleanMessage(s, try m.read(s, "MERGE_MSG") orelse return error.NoMessage);
    const side = try base.resolve(s.repo, std.mem.trim(u8, other, "\n"));
    const id = try m.make(s, &.{ head, side }, null, msg);
    try b.state("COMMIT_EDITMSG", msg);
    try b.finish(fmt(s, "commit (merge): {s}", .{std.mem.sliceTo(msg, '\n')}), &.{.{ .name = "HEAD", .old = head, .new = id }});
    try @import("merge2.zig").run(s, "", &.{}, null);
    try m.summary(s, id, false, false);
}
fn squashMessage(s: *State, head: Oid, side: Oid) !Str {
    var walker = log.Walker{ .repo = s.repo };
    try walker.include(side);
    try walker.exclude(head);
    var out: std.Io.Writer.Allocating = .init(s.ctx.gpa);
    try out.writer.writeAll("Squashed commit of the following:\n");
    for (try walker.walk(.{ .merges = false })) |rec| {
        try out.writer.print("\ncommit {s}\nAuthor: {s} <{s}>\nDate:   {s}\n\n", .{ m.hex(s, rec.oid), rec.author.name, rec.author.email, try @import("log_date.zig").format(s.ctx, rec.author.date, .default) });
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, rec.message, "\n"), '\n');
        while (lines.next()) |line| try out.writer.print("    {s}\n", .{line});
    }
    return out.written();
}
fn merge(s: *State, args: Args) !void {
    var ff: enum { yes, no, only } = .yes;
    if (s.cfg.get("merge", "ff")) |v| ff = if (eq(v, "only")) .only else if (eq(v, "0") or eq(v, "false") or eq(v, "off") or eq(v, "no")) .no else .yes;
    var key: ?Str = null;
    var verify = true;
    var no_sign = false;
    var commit = true;
    var explicit = false;
    var squash = false;
    var quiet = false;
    var stats = refs.boolean(s.cfg.get("merge", "stat"), true);
    var unrelated = false;
    var msg: ?Str = null;
    const a = s.ctx.gpa;
    var opts: std.ArrayList(Str) = .empty;
    if (try branch.current(s)) |cur| {
        if (s.cfg.get(fmt(s, "branch.{s}", .{cur}), "mergeoptions")) |values| {
            var it = std.mem.tokenizeAny(u8, values, " \t");
            while (it.next()) |value| try opts.append(a, value);
        }
    }
    for (args) |arg| try opts.append(a, arg);
    var names: std.ArrayList(Str) = .empty;
    var shortlog = refs.boolean(s.cfg.get("merge", "log"), false);
    var i: usize = 0;
    if (args.len == 1 and (eq(args[0], "--abort") or eq(args[0], "--continue"))) return resumeMerge(s, eq(args[0], "--abort"));
    const strategies = @import("merge2_strategy.zig");
    var strategy: strategies.Options = .{};
    var rr_auto: ?bool = null;
    while (i < opts.items.len) : (i += 1) {
        const arg = opts.items[i];
        if (@import("merge2.zig").option(arg, &rr_auto)) continue;
        if (try strategy.parse(s, opts.items, &i)) continue;
        if (eq(arg, "--no-verify") or eq(arg, "--verify")) {
            verify = eq(arg, "--verify");
            continue;
        }
        if (eq(arg, "--no-gpg-sign")) {
            no_sign = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-S") or eq(arg, "--gpg-sign") or std.mem.startsWith(u8, arg, "--gpg-sign=")) {
            no_sign = false;
            key = if (arg[1] == 'S') arg[2..] else if (arg.len > 10) arg[11..] else "";
            continue;
        }
        if (eq(arg, "--ff-only")) {
            ff = .only;
            continue;
        }
        if (eq(arg, "--ff")) {
            ff = .yes;
            continue;
        }
        if (eq(arg, "--no-ff")) {
            ff = .no;
            continue;
        }
        if (eq(arg, "--squash") or eq(arg, "--no-squash")) {
            squash = eq(arg, "--squash");
            continue;
        }
        if (eq(arg, "--commit") or eq(arg, "--no-commit")) {
            commit = eq(arg, "--commit");
            explicit = commit;
            continue;
        }
        if (eq(arg, "--no-stat") or eq(arg, "-n")) {
            stats = false;
            continue;
        }
        if (eq(arg, "--stat") or eq(arg, "--summary")) {
            stats = true;
            continue;
        }
        if (eq(arg, "--log") or eq(arg, "--no-log")) {
            shortlog = eq(arg, "--log");
            continue;
        }
        if (eq(arg, "-q") or eq(arg, "--quiet")) {
            quiet = true;
            continue;
        }
        if (eq(arg, "--allow-unrelated-histories")) {
            unrelated = true;
            continue;
        }
        if (eq(arg, "--no-edit") or eq(arg, "--")) continue;
        if (eq(arg, "-m")) {
            i += 1;
            if (i >= opts.items.len) return s.usage("merge");
            msg = opts.items[i];
        } else if (std.mem.startsWith(u8, arg, "-")) return s.usage("merge") else try names.append(a, arg);
    }
    if (names.items.len == 0) return s.fatal("No remote for the current branch.", .{});
    if (squash and explicit) return s.fatal("options '--squash' and '--commit.' cannot be used together", .{});
    if (squash and ff == .no) return s.fatal("options '--squash' and '--no-ff.' cannot be used together", .{});
    var b = try Batch.begin(s);
    defer b.deinit();
    try m.resolved(s);
    if (try m.read(s, "MERGE_HEAD") != null) return s.fatal("You have not concluded your merge (MERGE_HEAD exists).", .{});
    var store = refs.Store{ .repo = s.repo };
    const previous = (try store.follow("HEAD")).value.oid;
    var target = names.items[0];
    // An unborn branch cannot be initialized from a not-for-merge entry.
    if (previous == null and eq(target, "FETCH_HEAD")) {
        const record = try m.read(s, "FETCH_HEAD") orelse "";
        if (std.mem.indexOf(u8, std.mem.sliceTo(record, '\n'), "\tnot-for-merge\t") != null) return s.fatal("FETCH_HEAD - not something we can merge", .{});
    }
    var side = base.resolve(s.repo, target) catch return s.fatal("{s} - not something we can merge", .{target});
    const head = previous orelse {
        if (names.items.len != 1 or squash or ff == .no or s.idx.entries.items.len != 0) return s.fatal("Unsupported merge into empty head", .{});
        try m.replace(&b, try m.tree(s, side), false);
        return b.finish("initial pull", &.{.{ .name = "HEAD", .old = Oid{ .algo = s.repo.algo }, .new = side }});
    };
    if (names.items.len > 1) {
        var tips: std.ArrayList(Oid) = .empty;
        try tips.append(a, head);
        for (names.items) |name| try tips.append(a, try base.resolve(s.repo, name));
        const independent = try base.bases(s.repo, tips.items, .independent);
        if (independent.len > 1 + @as(usize, @intFromBool(independent[0].eql(head)))) {
            if (!commit or squash or ff == .only or shortlog) return s.fatal("Unsupported multi-head merge options", .{});
            const multi = strategies.Multi{ .options = strategy, .msg = msg, .quiet = quiet, .stats = stats, .no_ff = ff == .no };
            return multi.merge(&b, tips.items, names.items, independent);
        }
        for (independent) |tip| {
            if (tip.eql(head)) continue;
            side = tip;
            for (names.items, tips.items[1..]) |name, id| if (id.eql(tip)) {
                target = name;
                break;
            };
        }
    }
    const common = try base.bases(s.repo, &.{ head, side }, .normal);
    if (common.len > 1) return s.fatal("Multiple merge bases require a recursive virtual base, which is unsupported", .{});
    if (common.len == 0 and !unrelated) return s.fatal("refusing to merge unrelated histories", .{});
    try b.state("ORIG_HEAD", fmt(s, "{s}\n", .{m.hex(s, head)}));
    const w = s.ctx.out;
    if (common.len != 0 and common[0].eql(side)) {
        try b.finish("", &.{});
        if (!quiet) try w.writeAll("Already up to date.\n");
        return;
    }
    const method = strategy.strategy orelse .ort;
    const fast = method != .ours and method != .subtree and ff != .no and common.len > 0 and common[0].eql(head);
    if (!fast and ff == .only) {
        try b.finish("", &.{});
        if (refs.boolean(s.cfg.get("advice", "diverging"), true)) try s.ctx.err.writeAll(diverging_hint);
        return s.fatal("Not possible to fast-forward, aborting.", .{});
    }
    const ours = try m.tree(s, head);
    const theirs = try m.tree(s, side);
    if (!fast and !try m.equal(s, s.idx, ours)) return s.fatal("Your index contains uncommitted changes.", .{});
    var id = side;
    var action: Str = if (fast) "Fast-forward" else "Merge made by the 'ort' strategy.";
    if (fast) {
        if (!quiet) try w.print("Updating {s}..{s}\n", .{ branch.short(s, head), branch.short(s, side) });
        try m.fastForward(&b, ours, theirs);
        if (!quiet) try w.writeAll("Fast-forward\n");
    } else {
        const cur = strategy.into orelse try branch.current(s) orelse "HEAD";
        const title = if (msg) |v| v else blk: {
            const ref = store.lookup(target);
            const kind: Str = if (ref == null) "commit" else if (std.mem.startsWith(u8, ref.?.name, "refs/tags/")) "tag" else "branch";
            break :blk fmt(s, "Merge {s} '{s}'{s}", .{ kind, target, if (eq(cur, "master") or eq(cur, "main")) "" else fmt(s, " into {s}", .{cur}) });
        };
        var message = fmt(s, "{s}\n", .{std.mem.trimEnd(u8, title, "\n")});
        if (shortlog) {
            var walker = log.Walker{ .repo = s.repo };
            try walker.include(side);
            try walker.exclude(head);
            var out: std.Io.Writer.Allocating = .init(a);
            const ref = store.lookup(target);
            const kind: Str = if (ref != null and std.mem.startsWith(u8, ref.?.name, "refs/tags/")) "tag" else "branch";
            const label = if (eq(kind, "tag")) fmt(s, "tag '{s}'", .{target}) else target;
            try out.writer.print("{s}\n* {s}:\n", .{ message, label });
            for (try walker.walk(.{ .merges = false, .limit = 20 })) |rec| try out.writer.print("  {s}\n", .{(try log.Message.parse(a, rec.message)).subject});
            message = out.written();
        }
        const merged = try strategies.apply(&b, strategy, try m.tree(s, if (common.len == 0) null else common[0]), ours, theirs, .{ "HEAD", if (common.len == 0) "empty tree" else branch.short(s, common[0]), target }, &action);
        if (merged.paths.len != 0 or !commit or squash) {
            if (method == .ort) try b.state("AUTO_MERGE", fmt(s, "{s}\n", .{m.hex(s, merged.auto)}));
            if (!squash) {
                try b.state("MERGE_HEAD", fmt(s, "{s}\n", .{m.hex(s, side)}));
                try b.state("MERGE_MODE", if (ff == .no) "no-ff" else "");
            }
            if (!squash or merged.paths.len > 0) try b.state("MERGE_MSG", try merged.message(s, if (squash) "" else message));
            if (merged.paths.len != 0) {
                if (squash) {
                    try b.state("SQUASH_MSG", try squashMessage(s, head, side));
                    if (!quiet) try w.writeAll("Squash commit -- not updating HEAD\n");
                }
                try b.finish("", &.{});
                try @import("merge2.zig").run(s, "", &.{}, rr_auto);
                try w.writeAll("Automatic merge failed; fix conflicts and then commit the result.\n");
                return error.Refused;
            }
            if (!quiet) try s.ctx.err.writeAll("Automatic merge went well; stopped before committing as requested\n");
            if (!squash) return b.finish("", &.{});
        } else {
            message = try @import("sign_hooks.zig").mergeMessage(s, message, verify);
            id = try m.makeSigned(s, &.{ head, side }, null, message, key, no_sign);
            if (!quiet) try w.print("{s}\n", .{action});
        }
    }
    if (squash) {
        try b.state("SQUASH_MSG", try squashMessage(s, head, side));
        try b.finish("", &.{});
        if (!quiet) try w.writeAll("Squash commit -- not updating HEAD\n");
    } else try b.finish(fmt(s, "{s}: {s}", .{ s.ctx.env.get("GIT_REFLOG_ACTION") orelse fmt(s, "merge {s}", .{target}), action }), &.{.{ .name = "HEAD", .old = head, .new = id }});
    _ = try @import("sign_hooks.zig").run(s, "post-merge", &.{if (squash) "1" else "0"}, .{});
    if (stats and !quiet and (fast or !squash)) try m.display(s, ours, if (fast) theirs else s.idx, w, .{ .stat = true, .summary = true });
}

pub const diverging_hint = "hint: Diverging branches can't be fast-forwarded, you need to either:\nhint: \nhint: \tgit merge --no-ff\nhint: \nhint: or:\nhint: \nhint: \tgit rebase\nhint: \nhint: Disable this message with \"git config advice.diverging false\"\n";
