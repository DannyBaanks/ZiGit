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
    if (eq(cmd, "read-tree") and @import("cmd_checkout.zig").mergeArgs(args)) {
        var n: usize = 0;
        for (args) |arg| if (!std.mem.startsWith(u8, arg, "-")) {
            n += 1;
        };
        return n == 3;
    }
    return eq(cmd, "merge") or eq(cmd, "cherry-pick") or eq(cmd, "revert") or eq(cmd, "rebase");
}
pub fn run(ctx: *Ctx, cmd: Str, args: Args) void {
    var r = ctx.openRepo();
    const cwd = std.process.currentPathAlloc(ctx.io, ctx.gpa) catch ctx.die("cannot get cwd", .{});
    var s = ci.initState(ctx, &r, cwd) catch |e| ctx.die("{t}", .{e});
    s.cfg = refs.readConfig(&r) catch |e| ctx.die("{t}", .{e});
    execute(&s, cmd, args) catch |e| switch (e) {
        error.Reported => ctx.exit(128),
        error.Refused => ctx.exit(1),
        error.Usage => ctx.exit(129),
        else => ctx.die("{s}: {t}", .{ cmd, e }),
    };
    ctx.exit(s.code);
}
fn execute(s: *ci.State, cmd: Str, args: Args) !void {
    if (eq(cmd, "read-tree")) return @import("merge_tree.zig").read(s, args);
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
        try m.replace(&b, try m.tree(s, head), true);
        return b.finish("reset: moving to HEAD", &.{.{ .name = "HEAD", .old = head, .new = head }});
    }
    try m.resolved(s);
    const msg = try m.cleanMessage(s, try m.read(s, "MERGE_MSG") orelse return error.NoMessage);
    const side = try base.resolve(s.repo, std.mem.trim(u8, other, "\n"));
    const id = try m.make(s, &.{ head, side }, null, msg);
    try b.state("COMMIT_EDITMSG", msg);
    try b.finish(fmt(s, "commit (merge): {s}", .{std.mem.sliceTo(msg, '\n')}), &.{.{ .name = "HEAD", .old = head, .new = id }});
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
    if (s.cfg.get("merge", "ff")) |v| ff = if (eq(v, "only")) .only else if (refs.boolean(v, true)) .yes else .no;
    var commit = true;
    var explicit = false;
    var squash = false;
    var quiet = false;
    var stats = refs.boolean(s.cfg.get("merge", "stat"), true);
    var unrelated = false;
    var msg: ?Str = null;
    var name: ?Str = null;
    var i: usize = 0;
    if (args.len == 1 and (eq(args[0], "--abort") or eq(args[0], "--continue"))) return resumeMerge(s, eq(args[0], "--abort"));
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--ff-only")) ff = .only else if (eq(arg, "--no-ff")) ff = .no else if (eq(arg, "--ff")) ff = .yes else if (eq(arg, "--squash")) squash = true else if (eq(arg, "--no-commit")) {
            commit = false;
            explicit = false;
        } else if (eq(arg, "--commit")) {
            commit = true;
            explicit = true;
        } else if (eq(arg, "--no-stat") or eq(arg, "-n")) stats = false else if (eq(arg, "--stat")) stats = true else if (eq(arg, "-q") or eq(arg, "--quiet")) quiet = true else if (eq(arg, "--allow-unrelated-histories")) unrelated = true else if (eq(arg, "--no-edit") or eq(arg, "--strategy=ort") or eq(arg, "--")) continue else if (eq(arg, "-m") or eq(arg, "-s") or eq(arg, "--strategy")) {
            i += 1;
            if (i >= args.len) return s.usage("merge");
            if (eq(arg, "-m")) msg = args[i] else if (!eq(args[i], "ort")) return s.fatal("Only the ort strategy is supported", .{});
        } else if (std.mem.startsWith(u8, arg, "-")) return s.usage("merge") else if (name != null) return s.fatal("Octopus merges are unsupported", .{}) else name = arg;
    }
    const target = name orelse return s.fatal("No remote for the current branch.", .{});
    if (squash and explicit) return s.fatal("options '--squash' and '--commit.' cannot be used together", .{});
    if (squash and ff == .no) return s.fatal("options '--squash' and '--no-ff.' cannot be used together", .{});
    var b = try Batch.begin(s);
    defer b.deinit();
    try m.resolved(s);
    if (try m.read(s, "MERGE_HEAD") != null) return s.fatal("You have not concluded your merge (MERGE_HEAD exists).", .{});
    const head = try base.resolve(s.repo, "HEAD");
    const side = base.resolve(s.repo, target) catch return s.fatal("{s} - not something we can merge", .{target});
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
    const fast = ff != .no and common.len > 0 and common[0].eql(head);
    if (!fast and ff == .only) {
        if (refs.boolean(s.cfg.get("advice", "diverging"), true)) try s.ctx.err.writeAll("hint: Diverging branches can't be fast-forwarded, you need to either:\nhint: \nhint: \tgit merge --no-ff\nhint: \nhint: or:\nhint: \nhint: \tgit rebase\nhint: \nhint: Disable this message with \"git config advice.diverging false\"\n");
        return s.fatal("Not possible to fast-forward, aborting.", .{});
    }
    const ours = try m.tree(s, head);
    const theirs = try m.tree(s, side);
    if (!try m.equal(s, s.idx, ours)) return s.fatal("Your index contains uncommitted changes.", .{});
    var id = side;
    const action: Str = if (fast) "Fast-forward" else "Merge made by the 'ort' strategy.";
    if (fast) {
        try m.replace(&b, theirs, false);
        if (!quiet) try w.print("Updating {s}..{s}\nFast-forward\n", .{ branch.short(s, head), branch.short(s, side) });
    } else {
        const cur = try branch.current(s) orelse "HEAD";
        const title = if (msg) |v| v else blk: {
            var store = refs.Store{ .repo = s.repo };
            const ref = store.lookup(target);
            const kind: Str = if (ref == null) "commit" else if (std.mem.startsWith(u8, ref.?.name, "refs/tags/")) "tag" else "branch";
            break :blk fmt(s, "Merge {s} '{s}'{s}", .{ kind, target, if (eq(cur, "master") or eq(cur, "main")) "" else fmt(s, " into {s}", .{cur}) });
        };
        const message = fmt(s, "{s}\n", .{std.mem.trimEnd(u8, title, "\n")});
        const merged = try m.apply(&b, try m.tree(s, if (common.len == 0) null else common[0]), ours, theirs, .{ "HEAD", if (common.len == 0) "empty tree" else branch.short(s, common[0]), target });
        if (merged.paths.len != 0 or !commit or squash) {
            try b.state("AUTO_MERGE", fmt(s, "{s}\n", .{m.hex(s, merged.auto)}));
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
                try w.writeAll("Automatic merge failed; fix conflicts and then commit the result.\n");
                return error.Refused;
            }
            if (!quiet) try s.ctx.err.writeAll("Automatic merge went well; stopped before committing as requested\n");
            if (!squash) return b.finish("", &.{});
        } else {
            id = try m.make(s, &.{ head, side }, null, message);
            if (!quiet) try w.print("{s}\n", .{action});
        }
    }
    if (squash) {
        try b.state("SQUASH_MSG", try squashMessage(s, head, side));
        try b.finish("", &.{});
        if (!quiet) try w.writeAll("Squash commit -- not updating HEAD\n");
    } else try b.finish(fmt(s, "merge {s}: {s}", .{ target, action }), &.{.{ .name = "HEAD", .old = head, .new = id }});
    if (stats and !quiet and (fast or !squash)) try m.display(s, ours, s.idx, w, .{ .stat = true, .summary = true });
}
