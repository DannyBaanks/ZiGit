//! Non-interactive merge-backend replay. Keep HEAD detached while picking.
//! The original branch is moved only after all picks have succeeded.
const std = @import("std");
const ci = @import("cmd_index.zig");
const branch = @import("checkout_branch.zig");
const fmt = branch.fmt;
const resolve = branch.commit;
const Oid = @import("object.zig").Oid;
const m = @import("merge.zig");
const seq = @import("sequencer.zig");
const Batch = @import("merge_store.zig").Batch;
const refs = @import("refs.zig");
const log = @import("log.zig");
const State = ci.State;
const Str = []const u8;
const List = std.ArrayList(Oid);
const prefix = "rebase-merge/";
const stop_files = &[_]Str{ prefix ++ "stopped-sha", prefix ++ "author-script", prefix ++ "message", prefix ++ "patch" };
const files = &[_]Str{
    prefix ++ "head-name",
    prefix ++ "onto",
    prefix ++ "orig-head",
    prefix ++ "end",
    prefix ++ "msgnum",
    prefix ++ "interactive",
    prefix ++ "drop_redundant_commits",
    prefix ++ "no-reschedule-failed-exec",
    prefix ++ "done",
    prefix ++ "git-rebase-todo",
    prefix ++ "git-rebase-todo.backup",
    prefix ++ "quiet",
};
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
fn load(s: *State, comptime name: Str) !Str {
    return try seq.saved(s, prefix ++ name) orelse error.MissingState;
}
fn number(s: *State, n: usize) Str {
    return fmt(s, "{d}\n", .{n});
}
fn quote(s: *State, value: Str) !Str {
    return std.mem.replaceOwned(u8, s.ctx.gpa, value, "'", "'\\''");
}
const Rebase = struct {
    s: *State,
    rewritten: std.ArrayList(u8) = .empty,
    head: Oid,
    original: Oid,
    onto: Oid,
    name: Str,
    quiet: bool,
    rr_auto: ?bool = null,
    done: Str = "",
    total: usize,

    fn progress(r: Rebase, b: *Batch, remaining: []const Oid) !void {
        try b.state(prefix ++ "msgnum", number(r.s, r.total - remaining.len));
        try b.state(prefix ++ "done", r.done);
        try b.state(prefix ++ "git-rebase-todo", try seq.todo(r.s, remaining, "pick", true));
    }
    fn start(r: *Rebase, onto_name: Str, ids: []const Oid) !void {
        const s = r.s;
        var b = try Batch.begin(s);
        defer b.deinit();
        try m.resolved(s);
        for (s.idx.entries.items) |*e| if (try s.changed(e.*, try s.stat(e.path, e))) return s.fatal("cannot rebase: You have unstaged changes.", .{});
        if (!try m.equal(s, s.idx, try m.tree(s, r.original))) return s.fatal("cannot rebase: Your index contains uncommitted changes.", .{});
        try m.replace(&b, try m.tree(s, r.onto), false);
        try b.state("ORIG_HEAD", seq.line(s, r.original));
        try b.state(prefix ++ "head-name", fmt(s, "{s}\n", .{r.name}));
        try b.state(prefix ++ "orig-head", seq.line(s, r.original));
        try b.state(prefix ++ "onto", seq.line(s, r.onto));
        try b.state(prefix ++ "end", number(s, r.total));
        try b.state(prefix ++ "interactive", "");
        try b.state(prefix ++ "drop_redundant_commits", "");
        try b.state(prefix ++ "no-reschedule-failed-exec", "");
        if (r.quiet) try b.state(prefix ++ "quiet", "");
        try b.state(prefix ++ "git-rebase-todo.backup", try seq.todo(s, ids, "pick", true));
        try r.progress(&b, ids);
        try b.finish(fmt(s, "{s} (start): checkout {s}", .{ s.ctx.env.get("GIT_REFLOG_ACTION") orelse "rebase", onto_name }), &.{.{ .name = "HEAD", .old = r.head, .new = r.onto, .no_deref = true }});
        r.head = r.onto;
    }
    fn stop(r: Rebase, b: *Batch, rec: log.Record, result: m.Result) !void {
        const s = r.s;
        try b.state("REBASE_HEAD", seq.line(s, rec.oid));
        try b.state("MERGE_MSG", try result.message(s, rec.message));
        try b.state(prefix ++ "message", fmt(s, "{s}\n", .{rec.message}));
        try b.state(prefix ++ "stopped-sha", seq.line(s, rec.oid));
        try b.state(prefix ++ "author-script", fmt(s, "GIT_AUTHOR_NAME='{s}'\nGIT_AUTHOR_EMAIL='{s}'\nGIT_AUTHOR_DATE='@{s}'\n", .{ try quote(s, rec.author.name), try quote(s, rec.author.email), try quote(s, rec.author.date) }));
        var patch: std.Io.Writer.Allocating = .init(s.ctx.gpa);
        try m.display(s, try m.tree(s, if (rec.parents.len == 0) null else rec.parents[0]), try m.tree(s, rec.tree), &patch.writer, .{ .patch = true });
        try b.state(prefix ++ "patch", patch.written());
        try b.finish("", &.{});
        const desc = fmt(s, "{s}... {s}", .{ branch.short(s, rec.oid), try seq.subject(s, rec) });
        try s.ctx.err.print("error: could not apply {s}\nhint: Resolve all conflicts manually, mark them as resolved with\nhint: \"git add/rm <conflicted_files>\", then run \"git rebase --continue\".\nhint: You can instead skip this commit: run \"git rebase --skip\".\nhint: To abort and get back to the state before \"git rebase\", run \"git rebase --abort\".\n", .{desc});
        try @import("merge2.zig").run(s, "", &.{}, r.rr_auto);
        try s.ctx.err.print("Could not apply {s}\n", .{desc});
        return error.Refused;
    }
    fn pick(r: *Rebase, rec: log.Record, rest: []const Oid) !void {
        const s = r.s;
        var b = try Batch.begin(s);
        defer b.deinit();
        try m.resolved(s);
        if (!try m.equal(s, s.idx, try m.tree(s, r.head))) return error.DirtyIndex;
        if (!r.quiet) try s.ctx.err.print("Rebasing ({d}/{d})\r", .{ r.total - rest.len, r.total });
        r.done = fmt(s, "{s}{s}", .{ r.done, try seq.todo(s, &.{rec.oid}, "pick", true) });
        try r.progress(&b, rest);
        const parent = if (rec.parents.len == 0) null else rec.parents[0];
        const result = try seq.replay(&b, rec, parent, false);
        try b.state("AUTO_MERGE", seq.line(s, result.auto));
        if (result.paths.len != 0) return r.stop(&b, rec, result);
        try b.state("REBASE_HEAD", null);
        if (result.auto.eql((try log.Record.read(s.repo, r.head)).tree) and parent != null and !rec.tree.eql((try log.Record.read(s.repo, parent.?)).tree)) {
            if (!r.quiet) try s.ctx.err.print("dropping {s} {s} -- patch contents already upstream\n", .{ m.hex(s, rec.oid), try seq.subject(s, rec) });
            return b.finish("", &.{});
        }
        const next = try m.make(s, &.{r.head}, rec.author, rec.message);
        try b.finish(fmt(s, "{s} (pick): {s}", .{ s.ctx.env.get("GIT_REFLOG_ACTION") orelse "rebase", try seq.subject(s, rec) }), &.{.{ .name = "HEAD", .old = r.head, .new = next }});
        try r.rewritten.appendSlice(s.ctx.gpa, fmt(s, "{s} {s}\n", .{ m.hex(s, rec.oid), m.hex(s, next) }));
        r.head = next;
    }
    fn proceed(r: *Rebase, skip: bool) !void {
        const s = r.s;
        const stopped = try seq.saved(s, prefix ++ "stopped-sha") orelse return;
        const rec = try log.Record.read(s.repo, try resolve(s, stopped));
        var b = try Batch.begin(s);
        defer b.deinit();
        try m.clear(&b, stop_files);
        try m.clear(&b, &.{ "AUTO_MERGE", "MERGE_MSG" });
        const old = try m.tree(s, r.head);
        if (skip) {
            try m.replace(&b, old, true);
            return b.finish("", &.{});
        }
        try m.resolved(s);
        if (try m.equal(s, s.idx, old)) return b.finish("", &.{});
        const msg = try m.cleanMessage(s, try m.read(s, "MERGE_MSG") orelse rec.message);
        const next = try m.make(s, &.{r.head}, rec.author, msg);
        try b.state("COMMIT_EDITMSG", msg);
        try b.finish(fmt(s, "rebase (continue): {s}", .{std.mem.sliceTo(msg, '\n')}), &.{.{ .name = "HEAD", .old = r.head, .new = next }});
        r.head = next;
        if (!r.quiet) try m.summary(s, next, false, true);
    }
    fn finish(r: Rebase, abort: bool) !void {
        const s = r.s;
        var b = try Batch.begin(s);
        defer if (b.done) s.repo.dir.deleteDir(s.ctx.io, "rebase-merge") catch {};
        defer b.deinit();
        const attached = !eq(r.name, "detached HEAD");
        if (attached and !std.mem.startsWith(u8, r.name, "refs/heads/")) return error.InvalidBranch;
        if (abort) {
            try m.replace(&b, try m.tree(s, r.original), true);
            try m.clear(&b, &.{ "AUTO_MERGE", "MERGE_MSG", "REBASE_HEAD" });
        }
        try m.clear(&b, stop_files);
        try m.clear(&b, files);
        const msg = fmt(s, "{s} ({s}): returning to {s}", .{ s.ctx.env.get("GIT_REFLOG_ACTION") orelse "rebase", if (abort) "abort" else "finish", r.name });
        if (attached) {
            if (!abort) {
                const update = fmt(s, "rebase (finish): {s} onto {s}", .{ r.name, m.hex(s, r.onto) });
                try branch.update(s, update, &.{.{ .name = r.name, .old = r.original, .new = r.head }});
            }
            try b.finish(msg, &.{.{ .name = "HEAD", .target = r.name }});
        } else if (abort) try b.finish(msg, &.{.{ .name = "HEAD", .new = r.original, .no_deref = true }}) else try b.finish("", &.{});

        if (!abort and !r.quiet) try s.ctx.err.print("\r\x1b[KSuccessfully rebased and updated {s}.\n", .{if (attached) r.name else "detached HEAD"});
    }
};
pub fn run(s: *State, args: []const [:0]const u8) !void {
    var onto: ?Str = null;
    var upstream: ?Str = null;
    var action: enum { start, proceed, skip, abort } = .start;
    var quiet = false;
    var rr_auto: ?bool = null;
    var verify = true;
    var force = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (@import("merge2.zig").option(arg, &rr_auto)) continue;
        if (eq(arg, "--no-verify") or eq(arg, "--verify")) {
            verify = eq(arg, "--verify");
        } else if (eq(arg, "--onto")) {
            i += 1;
            if (i >= args.len) return s.usage("rebase");
            onto = args[i];
        } else if (std.mem.startsWith(u8, arg, "--onto=")) {
            onto = arg[7..];
        } else if (eq(arg, "--continue")) {
            action = .proceed;
        } else if (eq(arg, "--abort")) {
            action = .abort;
        } else if (eq(arg, "--skip")) {
            action = .skip;
        } else if (eq(arg, "--merge") or eq(arg, "-m")) {
            continue;
        } else if (eq(arg, "-q") or eq(arg, "--quiet")) {
            quiet = true;
        } else if (eq(arg, "-f") or eq(arg, "--force-rebase")) {
            force = true;
        } else if (eq(arg, "-i") or eq(arg, "--interactive")) {
            return s.fatal("interactive rebase is unsupported", .{});
        } else if (upstream != null and i + 1 == args.len and !std.mem.startsWith(u8, arg, "-")) {
            if (try branch.occupied(s, arg)) |root| return s.fatal("'{s}' is already used by worktree at '{s}'", .{ arg, root });
            return s.usage("rebase");
        } else if (upstream != null or (arg.len > 1 and arg[0] == '-')) return s.usage("rebase") else upstream = if (eq(arg, "-")) "@{-1}" else arg;
    }
    const head = try resolve(s, "HEAD");
    var ids: List = .empty;
    const a = s.ctx.gpa;
    var r = Rebase{ .s = s, .head = head, .original = head, .onto = head, .name = "detached HEAD", .total = 0, .quiet = quiet, .rr_auto = rr_auto };
    const existing = try seq.saved(s, prefix ++ "head-name");
    if (action == .start) {
        if (existing != null or try m.read(s, "MERGE_HEAD") != null or try m.read(s, "CHERRY_PICK_HEAD") != null) return s.fatal("another operation is in progress", .{});
        const name = upstream orelse return s.fatal("No upstream specified", .{});
        const up = try resolve(s, name);
        const dest = onto orelse name;
        r.onto = try resolve(s, dest);
        const current = try branch.current(s);
        if (current) |cur| r.name = branch.full(s, cur);
        const bases = try @import("merge_base.zig").bases(s.repo, &.{ head, up }, .normal);
        if (!force and onto == null and bases.len == 1 and bases[0].eql(up)) {
            var b = try Batch.begin(s);
            defer b.deinit();
            if (!try m.equal(s, s.idx, try m.tree(s, head))) return error.DirtyIndex;
            for (s.idx.entries.items) |*e| if (try s.changed(e.*, try s.stat(e.path, e))) return error.DirtyWorktree;
            if (!quiet) try s.ctx.out.print("Current branch {s} is up to date.\n", .{current orelse "HEAD"});
            return;
        }
        var walk = log.Walker{ .repo = s.repo };
        try walk.include(head);
        try walk.exclude(up);
        try walk.exclude(r.onto);
        for (try walk.walk(.{ .order = .topo, .reverse = true, .merges = false })) |rec| try ids.append(a, rec.oid);
        r.total = ids.items.len;
        if (verify and try @import("sign_hooks.zig").run(s, "pre-rebase", &.{name}, .{}) != 0) return s.fatal("The pre-rebase hook refused to rebase.", .{});
        try r.start(dest, ids.items);
    } else {
        r.name = existing orelse return s.fatal("No rebase in progress?", .{});
        r.original = try resolve(s, try load(s, "orig-head"));
        r.onto = try resolve(s, try load(s, "onto"));
        r.quiet = try m.read(s, prefix ++ "quiet") != null;
        if (action == .abort or action == .skip) try @import("merge2.zig").run(s, "clear", &.{}, null);
        if (action == .abort) return r.finish(true);
        r.done = try m.read(s, prefix ++ "done") orelse "";
        r.total = try std.fmt.parseInt(usize, try load(s, "end"), 10);
        try seq.parseTodo(s, try load(s, "git-rebase-todo"), "pick", &ids);
        if (ids.items.len > r.total) return error.BadTodo;
        try r.proceed(action == .skip);
        if (action == .proceed) try @import("merge2.zig").run(s, "", &.{}, null);
    }
    for (ids.items, 0..) |id, k| try r.pick(try log.Record.read(s.repo, id), ids.items[k + 1 ..]);
    try r.finish(false);
    if (r.rewritten.items.len > 0) _ = try @import("sign_hooks.zig").run(s, "post-rewrite", &.{"rebase"}, .{ .data = r.rewritten.items });
}
