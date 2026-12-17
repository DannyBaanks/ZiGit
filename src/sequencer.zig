//! Each sequencer step publishes its index, worktree and remaining todo
//! together. The first todo line remains current while a conflict is open.
const std = @import("std");
const m = @import("merge.zig");
const State = @import("cmd_index.zig").State;
const Batch = @import("merge_store.zig").Batch;
const branch = @import("checkout_branch.zig");
const fmt = branch.fmt;
const resolve = branch.commit;
const Oid = @import("object.zig").Oid;
const log = @import("log.zig");
const Str = []const u8;
const List = std.ArrayList(Oid);
const Args = []const [:0]const u8;
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
pub fn subject(s: *State, rec: log.Record) !Str {
    return (try log.Message.parse(s.ctx.gpa, rec.message)).subject;
}
pub fn line(s: *State, id: Oid) Str {
    return fmt(s, "{s}\n", .{m.hex(s, id)});
}
pub fn saved(s: *State, path: Str) !?Str {
    return std.mem.trimEnd(u8, try m.read(s, path) orelse return null, "\n");
}
pub fn parseTodo(s: *State, text: Str, verb: Str, ids: *List) !void {
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |row| {
        var fields = std.mem.tokenizeScalar(u8, row, ' ');
        const action = fields.next() orelse continue;
        if (!eq(action, verb)) return error.UnsupportedTodo;
        try ids.append(s.ctx.gpa, try resolve(s, fields.next() orelse return error.BadTodo));
    }
}
pub fn todo(s: *State, ids: []const Oid, verb: Str, full: bool) !Str {
    var out: std.Io.Writer.Allocating = .init(s.ctx.gpa);
    for (ids) |id| try out.writer.print("{s} {s} {s}\n", .{ verb, if (full) m.hex(s, id) else branch.short(s, id), try subject(s, try log.Record.read(s.repo, id)) });
    return out.written();
}
pub fn replay(b: *Batch, rec: log.Record, parent: ?Oid, revert: bool) !m.Result {
    const s = b.s;
    const topic = fmt(s, "{s} ({s})", .{ branch.short(s, rec.oid), try subject(s, rec) });
    const ancestor = fmt(s, "parent of {s}", .{topic});
    const before = try m.tree(s, parent);
    const after = try m.tree(s, rec.tree);
    return m.apply(b, if (revert) after else before, s.idx, if (revert) before else after, .{ "HEAD", if (revert) topic else ancestor, if (revert) ancestor else topic });
}
const Action = enum { start, proceed, skip, abort };
const Options = struct {
    revert: bool,
    rr_auto: ?bool = null,
    no_commit: bool = false,
    origin: bool = false,
    mainline: ?usize = null,
    allow_empty: bool = false,
    keep: bool = false,
    ff: bool = false,
    action: Action = .start,
    fn name(o: Options) Str {
        return if (o.revert) "revert" else "cherry-pick";
    }
    fn verb(o: Options) Str {
        return if (o.revert) "revert" else "pick";
    }
    fn marker(o: Options) Str {
        return if (o.revert) "REVERT_HEAD" else "CHERRY_PICK_HEAD";
    }
    fn message(o: Options, s: *State, rec: log.Record, parent: ?Oid) !Str {
        const id = m.hex(s, rec.oid);
        if (o.revert) {
            const title = try subject(s, rec);
            const reverse = if (std.mem.startsWith(u8, title, "Revert \"") and !std.mem.startsWith(u8, title, "Revert \"Revert \"")) fmt(s, "Reapply {s}", .{title[7..]}) else fmt(s, "Revert \"{s}\"", .{title});
            const extra = if (rec.parents.len > 1) fmt(s, ", reversing\nchanges made to {s}", .{m.hex(s, parent.?)}) else "";
            return fmt(s, "{s}\n\nThis reverts commit {s}{s}.\n", .{ reverse, id, extra });
        }
        if (o.origin) return fmt(s, "{s}\n\n(cherry picked from commit {s})\n", .{ std.mem.trimEnd(u8, rec.message, "\n"), id });
        return rec.message;
    }
    fn report(o: Options, s: *State, rec: log.Record) !void {
        const w = s.ctx.err;
        try w.print("error: could not {s} {s}... {s}\n", .{ if (o.revert) "revert" else "apply", branch.short(s, rec.oid), try subject(s, rec) });
        if (o.no_commit) return w.writeAll("hint: after resolving the conflicts, mark the corrected paths\nhint: with 'git add <paths>' or 'git rm <paths>'\n");
        const cmd = o.name();
        try w.print("hint: After resolving the conflicts, mark them with\nhint: \"git add/rm <pathspec>\", then run\nhint: \"git {s} --continue\".\nhint: You can instead skip this commit with \"git {s} --skip\".\nhint: To abort and get back to the state before \"git {s}\",\nhint: run \"git {s} --abort\".\n", .{ cmd, cmd, cmd, cmd });
    }
    fn save(o: Options, b: *Batch, start: Oid, safety: Oid, ids: []const Oid) !void {
        const s = b.s;
        if (ids.len == 0) {
            try m.clear(b, &.{ "sequencer/head", "sequencer/todo", "sequencer/abort-safety", "sequencer/opts" });
            return;
        }
        try b.state("sequencer/head", line(s, start));
        try b.state("sequencer/abort-safety", line(s, safety));
        try b.state("sequencer/todo", try todo(s, ids, o.verb(), false));
        if (o.no_commit or o.origin or o.mainline != null) {
            try b.state("sequencer/opts", fmt(s, "[options]\n{s}{s}{s}", .{ if (o.no_commit) "\tno-commit = true\n" else "", if (o.origin) "\trecord-origin = true\n" else "", if (o.mainline) |n| fmt(s, "\tmainline = {d}\n", .{n}) else "" }));
        }
    }
};
fn range(s: *State, ids: *List, from: Str, to: Str, reverse: bool, count: usize) !void {
    var walk = log.Walker{ .repo = s.repo };
    try walk.include(try resolve(s, if (to.len == 0) "HEAD" else to));
    if (from.len > 0) try walk.exclude(try resolve(s, from));
    for (try walk.walk(.{ .reverse = reverse, .limit = count })) |rec| try ids.append(s.ctx.gpa, rec.oid);
}
pub fn run(s: *State, cmd: Str, args: Args) !void {
    var o = Options{ .revert = eq(cmd, "revert") };
    var sign = false;
    var ids: List = .empty;
    var exclude: ?Str = null;
    var count: ?usize = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (@import("merge2.zig").option(arg, &o.rr_auto)) continue;
        if (eq(arg, "--signoff") or eq(arg, "-s")) {
            sign = true;
        } else if (eq(arg, "--allow-empty-message")) {
            continue;
        } else if (eq(arg, "-n") or eq(arg, "--no-commit")) {
            o.no_commit = true;
        } else if (eq(arg, "-x")) {
            o.origin = true;
        } else if (eq(arg, "--continue")) {
            o.action = .proceed;
        } else if (eq(arg, "--abort")) {
            o.action = .abort;
        } else if (eq(arg, "--skip")) {
            o.action = .skip;
        } else if (eq(arg, "--ff")) {
            o.ff = true;
        } else if (eq(arg, "--allow-empty")) {
            o.allow_empty = true;
        } else if (eq(arg, "--keep-redundant-commits")) {
            o.keep = true;
        } else if (eq(arg, "--no-edit") or eq(arg, "--") or eq(arg, "--strategy=ort")) {
            continue;
        } else if (eq(arg, "--stdin")) {
            var it = std.mem.tokenizeAny(u8, s.ctx.readStdin(), " \n\t");
            while (it.next()) |name| try ids.append(s.ctx.gpa, try resolve(s, name));
        } else if (eq(arg, "-m") or eq(arg, "--mainline")) {
            i += 1;
            if (i >= args.len) return s.usage(cmd);
            o.mainline = std.fmt.parseInt(usize, args[i], 10) catch return s.usage(cmd);
            if (o.mainline == 0) return s.usage(cmd);
        } else if (arg.len > 1 and arg[0] == '-' and std.ascii.isDigit(arg[1])) {
            count = try std.fmt.parseInt(usize, arg[1..], 10);
        } else if (arg.len > 1 and arg[0] == '-') {
            return s.usage(cmd);
        } else if (std.mem.startsWith(u8, arg, "^")) {
            exclude = arg[1..];
        } else if (std.mem.indexOf(u8, arg, "..")) |at| {
            try range(s, &ids, if (at == 0) "HEAD" else arg[0..at], arg[at + 2 ..], !o.revert, std.math.maxInt(usize));
        } else if (exclude != null or count != null) {
            try range(s, &ids, exclude orelse "", arg, !o.revert, count orelse std.math.maxInt(usize));
        } else {
            const id = resolve(s, if (eq(arg, "-")) "@{-1}" else arg) catch return s.fatal("bad revision '{s}'", .{arg});
            try ids.append(s.ctx.gpa, id);
        }
    }
    var store = @import("refs.zig").Store{ .repo = s.repo };
    const zero = Oid{ .algo = s.repo.algo };
    var head = (try store.follow("HEAD")).value.oid orelse zero;
    if (head.eql(zero) and (o.revert or ids.items.len != 1)) return s.fatal("bad revision 'HEAD'", .{});
    var start = head;
    const pending = try saved(s, "sequencer/todo");
    const current = try saved(s, o.marker());
    if (o.action != .start) {
        if (ids.items.len != 0) return s.usage(cmd);
        if (pending) |text| {
            try parseTodo(s, text, o.verb(), &ids);
            start = try resolve(s, try saved(s, "sequencer/head") orelse return error.NoHead);
            if (try saved(s, "sequencer/opts")) |opts| {
                o.origin = std.mem.indexOf(u8, opts, "record-origin = true") != null;
                o.no_commit = std.mem.indexOf(u8, opts, "no-commit = true") != null;
                if (std.mem.indexOf(u8, opts, "mainline = ")) |pos| o.mainline = try std.fmt.parseInt(usize, std.mem.sliceTo(opts[pos + 11 ..], '\n'), 10);
            }
        } else if (current) |name| try ids.append(s.ctx.gpa, try resolve(s, name)) else return s.fatal("no {s} in progress", .{cmd});
    } else {
        if (pending != null or current != null or try m.read(s, "MERGE_HEAD") != null) return s.fatal("an operation is already in progress", .{});
        if (ids.items.len == 0) return s.usage(cmd);
    }
    const multiple = pending != null or ids.items.len > 1;
    const reset = o.action == .abort or o.action == .skip;
    for (ids.items, 0..) |id, k| {
        var b = try Batch.begin(s);
        defer b.deinit();
        const rest = ids.items[k + 1 ..];
        const rec = try log.Record.read(s.repo, id);
        const continuing = k == 0 and o.action == .proceed;
        if (k == 0 and reset) {
            if (try saved(s, "sequencer/abort-safety")) |expected| if (!eq(expected, m.hex(s, head))) return s.fatal("HEAD moved since the last sequencer step", .{});
            const dest = if (o.action == .abort) start else head;
            try m.replace(&b, try m.tree(s, dest), true);
            try m.clear(&b, &.{ o.marker(), "MERGE_MSG", "AUTO_MERGE" });
            try b.state("MERGE_RR", null);
            try b.state("ORIG_HEAD", line(s, head));
            if (multiple) try o.save(&b, start, dest, if (o.action == .abort) &.{} else rest);
            try b.finish(fmt(s, "reset: moving to {s}", .{m.hex(s, dest)}), &.{.{ .name = "HEAD", .old = head, .new = dest }});
            if (o.action == .abort) break;
            continue;
        }
        try m.resolved(s);
        if (rec.parents.len > 1 and o.mainline == null) return s.fatal("commit {s} is a merge but no -m option was given.", .{m.hex(s, id)});
        if (o.mainline) |n| if (n == 0 or n > rec.parents.len) return s.fatal("commit {s} does not have parent {d}", .{ m.hex(s, id), n });
        const parent = if (rec.parents.len == 0) null else rec.parents[(o.mainline orelse 1) - 1];
        const before = try m.tree(s, if (head.eql(zero)) null else head);
        var msg: Str = undefined;
        if (continuing) {
            msg = try m.cleanMessage(s, try m.read(s, "MERGE_MSG") orelse rec.message);
            try m.clear(&b, &.{ o.marker(), "MERGE_MSG", "AUTO_MERGE" });
        } else {
            if (!o.no_commit and !try m.equal(s, s.idx, before)) return s.fatal("your local changes would be overwritten by {s}.", .{cmd});
            msg = try o.message(s, rec, parent);
            if (sign) msg = try @import("cmd_commit.zig").signoff(s.ctx.gpa, msg, (try @import("commit_ident.zig").resolve(s.ctx, &s.cfg, "COMMITTER", null, null)).ident);
            const result = try replay(&b, rec, parent, o.revert);
            try b.state("AUTO_MERGE", line(s, result.auto));
            const empty = result.paths.len == 0 and !o.no_commit and !o.keep and try m.equal(s, s.idx, before) and !(o.allow_empty and try m.equal(s, try m.tree(s, parent), try m.tree(s, rec.tree)));
            if (result.paths.len > 0 or empty or o.no_commit) {
                try b.state("MERGE_MSG", try result.message(s, msg));
                if (o.revert or !o.no_commit) try b.state(o.marker(), line(s, id));
                const stop = result.paths.len > 0 or empty;
                if (multiple) try o.save(&b, start, head, if (stop) ids.items[k..] else rest);
                try b.finish("", &.{});
                if (stop) {
                    if (empty) try s.ctx.err.writeAll("The previous cherry-pick is now empty, possibly due to conflict resolution.\n") else {
                        try o.report(s, rec);
                        try @import("merge2.zig").run(s, "", &.{}, o.rr_auto);
                    }
                    return error.Refused;
                }
                continue;
            }
        }
        const fast = o.ff and !o.revert and parent != null and parent.?.eql(head);
        const next = if (fast) id else try m.make(s, if (head.eql(zero)) &.{} else &.{head}, if (o.revert) null else rec.author, msg);
        if (!fast) try b.state("COMMIT_EDITMSG", msg);
        if (multiple) try o.save(&b, start, next, rest);
        const action: Str = if (continuing) (if (o.revert) "commit" else "commit (cherry-pick)") else cmd;
        const message = fmt(s, "{s}: {s}", .{ action, std.mem.sliceTo(msg, '\n') });
        try b.finish(message, &.{.{ .name = "HEAD", .old = head, .new = next }});
        if (continuing) try @import("merge2.zig").run(s, "", &.{}, null);
        head = next;
        if (!fast) try m.summary(s, next, !continuing or !o.revert, true);
    }
    if (multiple) s.repo.dir.deleteDir(s.ctx.io, "sequencer") catch {};
}
