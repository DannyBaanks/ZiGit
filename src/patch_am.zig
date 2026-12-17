//! am's recoverable state is a numbered mailbox plus the metadata for the
//! current message. Never execute author-script or remove an unknown tree.
const std = @import("std");
const mem = std.mem;
const ci = @import("cmd_index.zig");
const State = ci.State;
const Batch = @import("merge_store.zig").Batch;
const merge = @import("merge.zig");
const refs = @import("refs.zig");
const Oid = @import("object.zig").Oid;
const patch = @import("patch.zig");
const mail = @import("patch_mail.zig");
const cmd = @import("cmd_patch.zig");
const fmt = @import("checkout_branch.zig").fmt;
const Str = []const u8;
const eq = patch.eq;
const starts = patch.starts;
const dir = "rebase-apply/";
const Mode = enum { start, abort, skip, quit, @"continue", show, diff, retry };
const Options = struct {
    mode: Mode = .start,
    three: bool = false,
    rr_auto: ?bool = null,
    sign: bool = false,
    quiet: bool = false,
    ignore_date: bool = false,
    author_time: bool = false,
    empty: enum { stop, drop, keep } = .stop,
    split: mail.Split = .{ .bare = true },
    info: mail.Options = .{},
    opts: patch.Options = .{},
    matching: @import("patch_match.zig").Match,
};
fn current(s: *State) !?Oid {
    var store = refs.Store{ .repo = s.repo };
    return (try store.follow("HEAD")).value.oid;
}
fn saved(s: *State, comptime name: Str) !Str {
    return mem.trimEnd(u8, try merge.read(s, dir ++ name) orelse "", "\n");
}
fn flag(value: bool) Str {
    return if (value) "t\n" else "f\n";
}
fn line(s: *State, id: ?Oid) Str {
    return if (id) |v| fmt(s, "{s}\n", .{merge.hex(s, v)}) else "\n";
}
fn file(s: *State, n: usize) Str {
    return fmt(s, dir ++ "{d:0>4}", .{n});
}
fn setup(s: *State, o: Options, letters: []const Str) !void {
    var b = try Batch.begin(s);
    defer b.deinit();
    const head = try current(s);
    const before = try merge.tree(s, head);
    var dirty: std.ArrayList(Str) = .empty;
    for (try @import("cmd_checkout.zig").unionPaths(s, &.{ s.idx, before })) |p| {
        if (!@import("cmd_checkout.zig").same(s.idx.find(p), before.find(p))) try dirty.append(s.ctx.gpa, p);
    }
    for (letters, 1..) |data, n| try b.state(file(s, n), data);
    try b.state(dir ++ "applying", "");
    try b.state(dir ++ "apply-opt", "");
    try b.state(dir ++ "next", "1\n");
    try b.state(dir ++ "last", fmt(s, "{d}\n", .{letters.len}));
    try b.state(dir ++ "abort-safety", line(s, head));
    try b.state(dir ++ "quiet", flag(o.quiet));
    try b.state(dir ++ "threeway", flag(o.three));
    try b.state(dir ++ "sign", flag(o.sign));
    try b.state(dir ++ "keep", if (o.info.keep == .other) "b\n" else flag(o.info.keep == .all));
    try b.state(dir ++ "utf8", flag(o.info.utf));
    try b.state(dir ++ "scissors", if (o.info.scissors) "t\n" else "");
    try b.state(dir ++ "messageid", flag(o.info.message_id));
    try b.state(dir ++ "quoted-cr", "");
    if (dirty.items.len != 0) try b.state(dir ++ "dirtyindex", "");
    try b.state("ORIG_HEAD", if (head != null) line(s, head) else null);
    try b.finish("", &.{});
    if (dirty.items.len != 0) return s.fatal("Dirty index: cannot apply patches (dirty: {s})", .{try mem.join(s.ctx.gpa, " ", dirty.items)});
}
const transient = [_]Str{ dir ++ "info", dir ++ "msg", dir ++ "patch", dir ++ "author-script", dir ++ "final-commit", dir ++ "patch-merge-index", dir ++ "dirtyindex" };
fn progress(b: *Batch, n: usize, last: usize, head: ?Oid) !void {
    const s = b.s;
    try merge.clear(b, &transient);
    if (n <= last) {
        try b.state(dir ++ "next", fmt(s, "{d}\n", .{n}));
        try b.state(dir ++ "abort-safety", line(s, head));
        return;
    }
    for (1..last + 1) |num| try b.state(file(s, num), null);
    inline for (.{ "next", "last", "abort-safety", "applying", "apply-opt", "quiet", "threeway", "sign", "keep", "utf8", "scissors", "messageid", "quoted-cr" }) |name| try b.state(dir ++ name, null);
}
fn close(s: *State) void {
    s.repo.dir.deleteDir(s.ctx.io, "rebase-apply") catch {};
}
fn quote(s: *State, text: Str) !Str {
    return mem.replaceOwned(u8, s.ctx.gpa, text, "'", "'\\''");
}
fn saveFailure(b: *Batch, m: mail.Mail, msg: Str) !void {
    const s = b.s;
    const script = fmt(s, "GIT_AUTHOR_NAME='{s}'\nGIT_AUTHOR_EMAIL='{s}'\nGIT_AUTHOR_DATE='{s}'\n", .{ try quote(s, m.name), try quote(s, m.email), try quote(s, m.date) });
    try b.state(dir ++ "info", m.info);
    try b.state(dir ++ "msg", m.message);
    try b.state(dir ++ "patch", m.diff);
    try b.state(dir ++ "author-script", script);
    try b.state(dir ++ "final-commit", msg);
    try b.finish("", &.{});
}
fn advice(s: *State, empty: bool) !u8 {
    try s.ctx.out.writeAll("When you have resolved this problem, run \"git am --continue\".\nIf you prefer to skip this patch, run \"git am --skip\" instead.\n");
    if (empty) try s.ctx.out.writeAll("To record the empty patch as an empty commit, run \"git am --allow-empty\".\n");
    try s.ctx.out.writeAll("To restore the original branch and stop patching, run \"git am --abort\".\n");
    return 128;
}
pub fn authorDate(s: *State, raw: Str) !Str {
    const when = if (mem.indexOfScalar(u8, raw, ',')) |i| raw[i + 1 ..] else raw;
    var fields = mem.tokenizeAny(u8, when, " \t");
    const day = fields.next() orelse return error.BadDate;
    const month = fields.next() orelse return error.BadDate;
    const year = fields.next() orelse return error.BadDate;
    const time = fields.next() orelse return error.BadDate;
    const zone = fields.next() orelse "+0000";
    const date = fmt(s, "{s} {s} {s} {s}", .{ month, day, year, time });
    const seconds = try @import("refs_date.zig").parse(date);
    const utc = @as(i64, @intCast(seconds)) - try @import("log_date.zig").offset(zone);
    if (utc < 0) return error.BadDate;
    return fmt(s, "{d} {s}", .{ utc, zone });
}
fn step(s: *State, o: Options, n: usize, last: usize) !u8 {
    const c = s.ctx;
    var b = try Batch.begin(s);
    defer b.deinit();
    const head = try current(s);
    const raw = try merge.read(s, file(s, n)) orelse return s.fatal("missing mail {d}", .{n});
    const m = try mail.Mail.parse(c, raw, o.info);
    const committer = (try @import("commit_ident.zig").resolve(c, &s.cfg, "COMMITTER", null, null)).ident;
    var msg = try @import("cmd_commit.zig").cleanup(c.gpa, fmt(s, "{s}\n\n{s}", .{ m.subject, m.message }), .whitespace, '#');
    if (o.sign) msg = try @import("cmd_commit.zig").signoff(c.gpa, msg, committer);
    if (o.mode == .@"continue") msg = try merge.read(s, dir ++ "final-commit") orelse msg;
    if (m.diff.len == 0 and o.empty == .drop) {
        if (!o.quiet) try c.out.print("Skipping: {s}\n", .{m.subject});
        try progress(&b, n + 1, last, head);
        try b.finish("", &.{});
        return 0;
    }
    if (m.diff.len == 0 and o.empty == .stop and o.mode != .@"continue") {
        try saveFailure(&b, m, msg);
        try c.out.writeAll("Patch is empty.\n");
        return advice(s, true);
    }
    const empty = m.diff.len == 0 and o.empty == .keep;
    if (!o.quiet) try c.out.print("{s}: {s}\n", .{ if (empty and o.mode != .@"continue") "Creating an empty commit" else "Applying", m.subject });
    if (o.mode == .@"continue") {
        for (s.idx.entries.items) |e| if (e.stage != 0) {
            try c.out.writeAll("You still have unmerged paths in your index.\nYou should 'git add' each file with resolved conflicts to mark them as such.\nYou might run `git rm` on a file to accept \"deleted by them\" for it.\n");
            return advice(s, false);
        };
        if (empty and !o.quiet and try merge.equal(s, s.idx, try merge.tree(s, head))) try c.out.writeAll("No changes - recorded it as an empty commit.\n");
        if (!empty and try merge.equal(s, s.idx, try merge.tree(s, head))) {
            try c.out.writeAll("No changes - did you forget to use 'git add'?\nIf there is nothing left to stage, chances are that something else\nalready introduced the same changes; you might want to skip this patch.\n");
            return advice(s, false);
        }
    } else if (!empty) {
        const result = try cmd.stageMail(&b, m.diff, m.subject, o.three, o.quiet, o.opts, o.matching);
        if (result != .clean) {
            try saveFailure(&b, m, msg);
            if (result == .conflict) {
                try @import("merge2.zig").run(s, "", &.{}, o.rr_auto);
                try c.err.writeAll("error: Failed to merge in the changes.\n");
            }
            try c.out.print("Patch failed at {d:0>4} {s}\n", .{ n, m.subject });
            try c.err.writeAll("hint: Use 'git am --show-current-patch=diff' to see the failed patch\n");
            return advice(s, false);
        }
        if (o.three and try merge.equal(s, s.idx, try merge.tree(s, head))) {
            if (!o.quiet) try c.out.writeAll("No changes -- Patch already applied.\n");
            try progress(&b, n + 1, last, head);
            try b.finish("", &.{});
            return 0;
        }
    }
    if (m.email.len == 0 or mem.indexOfAny(u8, m.email, "<>\n\r\x00") != null or mem.indexOfAny(u8, m.name, "<>\n\r\x00") != null) return s.fatal("invalid author identity", .{});
    const date = if (o.ignore_date or m.date.len == 0) fmt(s, "{d} +0000", .{@import("log_date.zig").now(c)}) else try authorDate(s, m.date);
    const author = @import("commit.zig").Ident{ .name = m.name, .email = m.email, .date = date };
    var who = committer;
    if (o.author_time) who.date = date;
    const bytes = try @import("commit.zig").build(c.gpa, try ci.writeTree(s, &.{}), if (head) |h| &.{h} else &.{}, author, who, msg);
    const id = try s.repo.writeObject(.commit, bytes);
    try progress(&b, n + 1, last, id);
    b.force_log = true;
    try b.finish(fmt(s, "am: {s}", .{m.subject}), &.{.{ .name = "HEAD", .old = head orelse .{ .algo = s.repo.algo }, .new = id }});
    if (o.mode == .@"continue") try @import("merge2.zig").run(s, "", &.{}, null);
    return 0;
}
fn reset(s: *State, mode: Mode, n: usize, last: usize) !void {
    var b = try Batch.begin(s);
    defer b.deinit();
    const head = try current(s);
    const safety = try saved(s, "abort-safety");
    const moved = !eq(safety, if (head) |id| merge.hex(s, id) else "");
    var target = head;
    const abort = mode == .abort;
    if (abort and moved) try s.ctx.err.writeAll("warning: You seem to have moved HEAD since the last 'am' failure.\nNot rewinding to ORIG_HEAD\n");
    const restore = mode != .quit and !(abort and moved) and try merge.read(s, dir ++ "dirtyindex") == null;
    if (restore) {
        try @import("merge2.zig").run(s, "clear", &.{}, null);
        if (abort) target = if (try merge.read(s, "ORIG_HEAD")) |id| try Oid.parseHex(s.repo.algo, mem.trimEnd(u8, id, "\n")) else null;
        try merge.replace(&b, try merge.tree(s, target), true);
    }
    try progress(&b, if (mode == .skip) n + 1 else last + 1, last, target);
    if (abort and restore and (target != null or head != null)) {
        b.force_log = true;
        try b.finish("am --abort", &.{.{ .name = "HEAD", .old = head, .new = target orelse .{ .algo = s.repo.algo } }});
    } else try b.finish("", &.{});
}
pub fn run(s: *State, args: []const [:0]const u8) !u8 {
    const c = s.ctx;
    var o: Options = .{ .matching = .{ .c = c } };
    o.info.message_id = ci.enabled(s.cfg.get("am", "messageid"), false);
    o.info.scissors = ci.enabled(s.cfg.get("mailinfo", "scissors"), false);
    o.three = ci.enabled(s.cfg.get("am", "threeway"), false);
    o.split.keep_cr = ci.enabled(s.cfg.get("am", "keepcr"), false);
    var paths: std.ArrayList(Str) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (@import("merge2.zig").option(arg, &o.rr_auto)) continue;
        if (eq(arg, "--abort")) {
            o.mode = .abort;
        } else if (eq(arg, "--quit")) {
            o.mode = .quit;
        } else if (eq(arg, "--skip")) {
            o.mode = .skip;
        } else if (eq(arg, "--continue") or eq(arg, "-r") or eq(arg, "--resolved")) {
            o.mode = .@"continue";
        } else if (eq(arg, "--retry")) {
            o.mode = .retry;
        } else if (eq(arg, "--show-current-patch") or eq(arg, "--show-current-patch=raw")) {
            if (o.mode == .diff) return error.Usage;
            o.mode = .show;
        } else if (eq(arg, "--show-current-patch=diff")) {
            if (o.mode == .show) return error.Usage;
            o.mode = .diff;
        } else if (eq(arg, "--3way") or eq(arg, "-3")) {
            o.three = true;
        } else if (eq(arg, "--no-3way")) {
            o.three = false;
        } else if (eq(arg, "--signoff") or eq(arg, "-s")) {
            o.sign = true;
        } else if (eq(arg, "--keep") or eq(arg, "-k")) {
            o.info.keep = .all;
        } else if (eq(arg, "--keep-non-patch") or eq(arg, "-b")) {
            o.info.keep = .other;
        } else if (eq(arg, "--quiet") or eq(arg, "-q")) {
            o.quiet = true;
        } else if (eq(arg, "--keep-cr")) {
            o.split.keep_cr = true;
        } else if (eq(arg, "--no-keep-cr")) {
            o.split.keep_cr = false;
        } else if (eq(arg, "--scissors")) {
            o.info.scissors = true;
        } else if (eq(arg, "--no-scissors")) {
            o.info.scissors = false;
        } else if (eq(arg, "--message-id") or eq(arg, "-m")) {
            o.info.message_id = true;
        } else if (eq(arg, "--no-utf8") or eq(arg, "-n")) {
            o.info.utf = false;
        } else if (eq(arg, "--utf8") or eq(arg, "-u")) {
            o.info.utf = true;
        } else if (eq(arg, "--committer-date-is-author-date")) {
            o.author_time = true;
        } else if (eq(arg, "--allow-empty")) {
            o.empty = .keep;
            o.mode = .@"continue";
        } else if (try cmd.option(args, &i, "--empty")) |v| {
            o.empty = std.meta.stringToEnum(@TypeOf(o.empty), v) orelse {
                try c.err.print("error: invalid value for '--empty': '{s}'\n", .{v});
                return 129;
            };
        } else if (eq(arg, "--ignore-date")) {
            o.ignore_date = true;
        } else if (eq(arg, "--ignore-whitespace") or eq(arg, "--ignore-space-change")) {
            o.matching.ignore = true;
        } else if (eq(arg, "--patch-format=mboxrd")) {
            o.split.rd = true;
        } else if (eq(arg, "--patch-format=mbox") or eq(arg, "--no-verify") or eq(arg, "--")) {
            continue;
        } else if (try cmd.option(args, &i, "--directory")) |v| {
            o.opts.dir = v;
        } else if (try cmd.option(args, &i, "-p")) |v| {
            o.opts.strip = try std.fmt.parseInt(u32, v, 10);
            o.opts.explicit = true;
        } else if (try cmd.option(args, &i, "-C")) |v| {
            o.matching.min = try std.fmt.parseInt(u32, v, 10);
        } else if (try cmd.option(args, &i, "--whitespace")) |v| {
            o.matching.ws = std.meta.stringToEnum(@TypeOf(o.matching.ws), v) orelse return error.Usage;
        } else if (starts(arg, "-") and arg.len != 1) c.usage("git am [<options>] [(<mbox> | <Maildir>)...]") else try paths.append(c.gpa, arg);
    }
    var next: usize = 1;
    var last: usize = 0;
    const existing = s.repo.dir.statFile(c.io, "rebase-apply", .{ .follow_symlinks = false }) catch |e| if (e == error.FileNotFound) null else return e;
    if (existing) |st| {
        if (st.kind == .directory and (o.mode == .quit or o.mode == .abort) and try merge.read(s, dir ++ "applying") == null and try merge.read(s, dir ++ "rebasing") == null) {
            if ((try saved(s, "next")).len == 0 and (try saved(s, "last")).len == 0) {
                var batch: Batch = .{ .s = s };
                {
                    defer batch.deinit();
                    try merge.clear(&batch, &.{ dir ++ "next", dir ++ "last" });
                    try batch.finish("", &.{});
                }
                close(s);
                return 0;
            }
        }
        if (st.kind != .directory or try merge.read(s, dir ++ "applying") == null) return s.fatal("previous rebase directory .git/rebase-apply still exists but mbox given.", .{});
        if (o.mode == .start) return s.fatal("previous rebase directory .git/rebase-apply still exists but mbox given.", .{});
        next = try std.fmt.parseInt(u32, try saved(s, "next"), 10);
        last = try std.fmt.parseInt(u32, try saved(s, "last"), 10);
        if (next == 0 or next > last or last > 100000) return error.InvalidState;
        o.three = o.three or eq(try saved(s, "threeway"), "t");
        o.sign = o.sign or eq(try saved(s, "sign"), "t");
        o.quiet = o.quiet or eq(try saved(s, "quiet"), "t");
        const keep = try saved(s, "keep");
        if (eq(keep, "t")) o.info.keep = .all;
        if (eq(keep, "b")) o.info.keep = .other;
        o.info.message_id = eq(try saved(s, "messageid"), "t");
        o.info.utf = eq(try saved(s, "utf8"), "t");
        if (o.mode == .show or o.mode == .diff) {
            try c.out.writeAll(try merge.read(s, if (o.mode == .show) file(s, next) else dir ++ "patch") orelse "");
            return 0;
        }
        if (o.mode == .quit or o.mode == .abort or o.mode == .skip) {
            try reset(s, o.mode, next, last);
            next += 1;
            if (o.mode != .skip or next > last) {
                close(s);
                return 0;
            }
            o.mode = .start;
        }
    } else {
        if (o.mode != .start) return s.fatal("Resolve operation not in progress, we are not resuming.", .{});
        if (paths.items.len == 0) try paths.append(c.gpa, "-");
        var messages: std.ArrayList(Str) = .empty;
        for (paths.items) |path| {
            const data = mail.readInput(c, path) catch return s.fatal("could not open '{s}' for reading: No such file or directory", .{path});
            if (data.len == 0 and !eq(path, "-")) {
                try c.err.writeAll("Patch format detection failed.\n");
                return 128;
            }
            try messages.appendSlice(c.gpa, try o.split.messages(c, data));
        }
        last = messages.items.len;
        if (last == 0) return 0;
        try setup(s, o, messages.items);
    }
    while (next <= last) : (next += 1) {
        const status = try step(s, o, next, last);
        if (status != 0) return status;
        o.mode = .start;
    }
    close(s);
    return 0;
}
