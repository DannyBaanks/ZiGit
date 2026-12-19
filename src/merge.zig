//! Shared three-way tree operation for merge and commit replay.
const std = @import("std");
const ci = @import("cmd_index.zig");
const index = @import("index.zig");
const co = @import("cmd_checkout.zig");
const branch = @import("checkout_branch.zig");
const merge_file = @import("merge_file.zig");
const output = @import("diff_output.zig");
const log = @import("log.zig");
const commit = @import("commit.zig");
const ident = @import("commit_ident.zig");
const refs = @import("refs.zig");
const diff = @import("diff.zig");
const State = ci.State;
const Str = []const u8;
const Entry = index.Entry;
const Index = index.Index;
const Oid = @import("object.zig").Oid;
const Batch = @import("merge_store.zig").Batch;
const same = co.same;
const fmt = branch.fmt;

pub fn hex(s: *State, id: Oid) Str {
    var buf: [64]u8 = undefined;
    return fmt(s, "{s}", .{id.hex(&buf)});
}
pub fn read(s: *State, name: Str) !?Str {
    return s.repo.dir.readFileAlloc(s.ctx.io, name, s.ctx.gpa, .unlimited) catch |e| if (e == error.FileNotFound) null else return e;
}
pub fn tree(s: *State, id: ?Oid) !Index {
    if (id) |oid| return co.tree(s, hex(s, oid));
    return .{};
}
pub fn equal(s: *State, l: Index, r: Index) !bool {
    for (try co.unionPaths(s, &.{ l, r })) |path| if (!same(l.find(path), r.find(path))) return false;
    return true;
}
pub fn resolved(s: *State) !void {
    for (s.idx.entries.items) |entry| if (entry.stage != 0) return s.fatal("Exiting because of an unresolved conflict.", .{});
}
pub fn replace(b: *Batch, target: Index, reset: bool) !void {
    const s = b.s;
    var result = Index{ .version = s.idx.version };
    for (try co.unionPaths(s, &.{ s.idx, target })) |p| {
        const old = s.idx.find(p);
        const next = target.find(p);
        if (same(old, next)) {
            if (old) |e| try result.put(s.ctx.gpa, e.*);
            continue;
        }
        try b.work(p, next, reset and old != null and old.?.stage != 0, false);
        if (next) |e| try result.put(s.ctx.gpa, e.*);
    }
    s.idx = result;
}
// A fast-forward carries unrelated staged edits through the checkout.
// Validate the whole transition before staging worktree files.
pub fn fastForward(b: *Batch, head: Index, target: Index) !void {
    const s = b.s;
    const a = s.ctx.gpa;
    var next = Index{ .version = s.idx.version };
    var blocked = [2]std.ArrayList(Str){ .empty, .empty };
    for (try co.unionPaths(s, &.{ s.idx, head, target })) |path| {
        const old = s.idx.find(path);
        const left = head.find(path);
        const right = target.find(path);
        if (same(left, right) or same(old, right)) {
            if (old) |e| try next.put(a, e.*);
            continue;
        }
        if (!same(old, left)) {
            try blocked[0].append(a, path);
            continue;
        }
        if (try s.stat(path, old)) |st| {
            if (old == null or try s.changed(old.?.*, st)) {
                try blocked[@intFromBool(old == null)].append(a, path);
                continue;
            }
        }
        if (right) |e| try next.put(a, e.*);
    }
    if (blocked[0].items.len + blocked[1].items.len != 0) {
        const w = s.ctx.err;
        for (blocked, 0..) |list, k| {
            if (list.items.len == 0) continue;
            try w.print("error: {s} would be overwritten by merge:\n", .{if (k == 0) "Your local changes to the following files" else "The following untracked working tree files"});
            for (list.items) |p| try w.print("\t{s}\n", .{p});
            try w.print("Please {s} before you merge.\n", .{if (k == 0) "commit your changes or stash them" else "move or remove them"});
        }
        try w.writeAll("Aborting\n");
        try b.finish("", &.{});
        return error.Refused;
    }
    try replace(b, next, false);
}
pub const Result = struct {
    auto: Oid,
    paths: []const Str,
    pub fn message(r: Result, s: *State, msg: Str) !Str {
        if (r.paths.len == 0) return msg;
        var out: std.Io.Writer.Allocating = .init(s.ctx.gpa);
        try out.writer.print("{s}\n# Conflicts:\n", .{msg});
        for (r.paths) |path| try out.writer.print("#\t{s}\n", .{path});
        return out.written();
    }
};
// Normalize a one-sided rename before comparing the three versions.
pub fn moves(s: *State, old: Index, new: Index, out: output.Output) ![]output.Change {
    var queue: std.ArrayList(output.Change) = .empty;
    for (try co.unionPaths(s, &.{ old, new })) |path| {
        const c = output.Change{ .old = file(s, old, path), .new = file(s, new, path) };
        if (!c.same()) try queue.append(s.ctx.gpa, c);
    }
    return @import("diff_rename.zig").detect(out, s.ctx.err, queue.items, .{ .mode = .rename, .empty = false });
}
pub fn relocate(s: *State, idx: *Index, src: Str, dest: Str) !void {
    var e = idx.find(src).?.*;
    _ = idx.remove(src);
    e.path = dest;
    try idx.put(s.ctx.gpa, e);
}
fn duplicate(s: *State, idx: Index) !Index {
    var copy = Index{ .version = idx.version };
    try copy.entries.appendSlice(s.ctx.gpa, idx.entries.items);
    return copy;
}
pub const Favor = @FieldType(merge_file.Options, "favor");
pub const Notice = struct { path: Str, other: ?Str = null, third: ?Str = null, kind: Str, text: Str };
pub const Notices = std.ArrayList(Notice);
fn notice(s: *State, list: ?*Notices, path: Str, kind: Str, comptime format: Str, args: anytype) !void {
    if (list) |items| {
        try items.append(s.ctx.gpa, .{ .path = path, .kind = kind, .text = fmt(s, format, args) });
    } else try s.ctx.out.print(format, args);
}

pub fn apply(b: *Batch, original: Index, left: Index, right: Index, labels: [3]Str) !Result {
    return applyFull(b.s, b, original, left, right, labels, .{});
}
// Mail replay stores the two reconstructed trees, without an AUTO_MERGE tree.
pub fn applyWithAutoTree(b: *Batch, original: Index, left: Index, right: Index, labels: [3]Str, write_auto: bool) !Result {
    return applyFull(b.s, b, original, left, right, labels, .{ .write_auto = write_auto });
}

// With no batch the caller owns a private index. Only objects are published.
pub fn applyTo(s: *State, batch: ?*Batch, original: Index, left: Index, right: Index, labels: [3]Str, favor: Favor, notices: ?*Notices) !Result {
    return applyFull(s, batch, original, left, right, labels, .{ .favor = favor, .notices = notices });
}

pub const ApplyOptions = struct {
    favor: Favor = .normal,
    notices: ?*Notices = null,
    write_auto: bool = true,
    report_removals: bool = false,
    depth: usize = 0,
    renames: ?bool = null,
};

pub fn applyFull(s: *State, batch: ?*Batch, original: Index, left: Index, right: Index, labels: [3]Str, options: ApplyOptions) !Result {
    const notices = options.notices;
    const favor = options.favor;
    const a = s.ctx.gpa;
    const w = s.ctx.out;
    var base = try duplicate(s, original);
    var ours = try duplicate(s, left);
    var theirs = try duplicate(s, right);
    if (options.renames orelse refs.boolean(s.cfg.get("merge", "renames"), true)) {
        const out = output.Output{ .a = a, .repo = s.repo, .w = w };
        const changes = [2][]const output.Change{ try moves(s, original, left, out), try moves(s, original, right, out) };
        for (changes, 0..) |list, k| {
            const other = if (k == 0) &theirs else &ours;
            for (list) |c| {
                if (c.move != .rename or base.find(c.old.path) == null) continue;
                if (other.find(c.old.path) != null and other.find(c.new.path) == null) {
                    try relocate(s, other, c.old.path, c.new.path);
                } else {
                    // When both sides choose the same destination, move only
                    // the ancestor. The two edits still have a common base.
                    if (k != 0) continue;
                    for (changes[1]) |opposite| {
                        if (opposite.move == .rename and std.mem.eql(u8, opposite.old.path, c.old.path) and std.mem.eql(u8, opposite.new.path, c.new.path)) break;
                    } else continue;
                }
                try relocate(s, &base, c.old.path, c.new.path);
            }
        }
    }
    var work = Index{ .version = s.idx.version };
    var result = Index{ .version = s.idx.version };
    var conflicts: std.ArrayList(Str) = .empty;
    for (try co.unionPaths(s, &.{ base, ours, theirs })) |path| {
        const ancestor = base.find(path);
        const x = ours.find(path);
        const y = theirs.find(path);
        var conflict = false;
        var merged: Entry = undefined;
        var chosen = x;
        if (same(x, ancestor)) {
            chosen = y;
            if (options.report_removals and x != null and y == null)
                try notice(s, notices, path, "Removing", "Removing {s}\n", .{path});
        } else if (!same(x, y) and !same(y, ancestor)) {
            if (x == null or y == null) {
                conflict = true;
                chosen = x orelse y;
                const deleted = if (x == null) labels[0] else labels[2];
                const modified = if (x == null) labels[2] else labels[0];
                try notice(s, notices, path, "CONFLICT (modify/delete)", "CONFLICT (modify/delete): {s} deleted in {s} and modified in {s}.  Version {s} of {s} left in tree.\n", .{ path, deleted, modified, modified, path });
            } else {
                merged = x.?.*;
                if (ancestor != null and ancestor.?.stat.mode == merged.stat.mode) merged.stat.mode = y.?.stat.mode;
                if (ancestor != null and ancestor.?.oid.eql(x.?.oid)) merged.oid = y.?.oid else if (!x.?.oid.eql(y.?.oid) and (ancestor == null or !ancestor.?.oid.eql(y.?.oid))) {
                    if (merged.stat.mode >> 12 != 8 or y.?.stat.mode >> 12 != 8) return error.UnsupportedTypeConflict;
                    const l = (try s.repo.readObject(&x.?.oid)).data;
                    const r = (try s.repo.readObject(&y.?.oid)).data;
                    const orig = if (ancestor) |e| (try s.repo.readObject(&e.oid)).data else "";
                    const driver = (try @import("attr.zig").lookup(s, path)).get("merge");
                    if (driver == .unset or driver.is("binary") or diff.binary(l) or diff.binary(r) or diff.binary(orig)) {
                        conflict = favor == .normal;
                        if (favor == .theirs) merged.oid = y.?.oid;
                        if (conflict) try notice(s, notices, path, "CONFLICT (binary)", "warning: Cannot merge binary files: {s} ({s} vs. {s})\n", .{ path, labels[0], labels[2] });
                    } else {
                        const m = try merge_file.merge(a, l, orig, r, .{ .labels = labels, .size = 7 + 2 * options.depth, .favor = if (driver.is("union")) .both else favor, .style = merge_file.style(s.cfg.get("merge", "conflictstyle")), .algorithm = .{ .algorithm = .histogram } });
                        merged.oid = try s.repo.writeObject(.blob, m.data);
                        conflict = m.conflicts != 0;
                    }
                    try notice(s, notices, path, "Auto-merging", "Auto-merging {s}\n", .{path});
                    if (conflict) try notice(s, notices, path, "CONFLICT (contents)", "CONFLICT ({s}): Merge conflict in {s}\n", .{ if (ancestor == null) "add/add" else "content", path });
                }
                chosen = &merged;
            }
        }
        if (chosen) |e| {
            for (path, 0..) |ch, i| if (ch == '/' and work.find(path[0..i]) != null) return s.fatal("directory/file conflict at '{s}' is unsupported", .{path});
            try work.put(a, e.*);
        }
        if (conflict) {
            try conflicts.append(a, path);
            try @import("merge_tree.zig").stages(s, &result, .{ ancestor, x, y });
        } else if (chosen) |e| try result.put(a, e.*);
    }
    if (batch) |b| try replace(b, work, false) else s.idx = work;
    const auto = if (options.write_auto) try ci.writeTree(s, &.{}) else Oid{ .algo = s.repo.algo };
    if (conflicts.items.len > 0 and options.depth == 0) s.idx = result;
    return .{ .auto = auto, .paths = conflicts.items };
}

pub fn make(s: *State, parents: []const Oid, author: ?commit.Ident, message: Str) !Oid {
    return makeSigned(s, parents, author, message, null, true);
}
pub fn makeSigned(s: *State, parents: []const Oid, author: ?commit.Ident, message: Str, key: ?Str, disable: bool) !Oid {
    const who = author orelse (try ident.resolve(s.ctx, &s.cfg, "AUTHOR", null, null)).ident;
    const committer = (try ident.resolve(s.ctx, &s.cfg, "COMMITTER", null, null)).ident;
    const bytes = try commit.build(s.ctx.gpa, try ci.writeTree(s, &.{}), parents, who, committer, message);
    return s.repo.writeObject(.commit, if (disable) bytes else try @import("sign.zig").sign(s.ctx, s.repo, &s.cfg, bytes, committer, key, false));
}
fn file(s: *State, idx: Index, path: Str) output.File {
    const e = idx.find(path) orelse return output.File.missing(path, s.repo.algo);
    return .{ .path = path, .oid = e.oid, .mode = e.stat.mode };
}
pub fn display(s: *State, before: Index, after: Index, w: *std.Io.Writer, formats: output.Formats) !void {
    const out = output.Output{ .a = s.ctx.gpa, .repo = s.repo, .w = w, .fmt = formats };
    try out.show(try moves(s, before, after, out));
}
pub fn summary(s: *State, id: Oid, date: bool, stats: bool) !void {
    const rec = try log.Record.read(s.repo, id);
    const name = try branch.current(s) orelse "detached HEAD";
    const w = s.ctx.out;
    try w.print("[{s} {s}] {s}\n", .{ name, branch.short(s, id), (try log.Message.parse(s.ctx.gpa, rec.message)).subject });
    if (!std.mem.eql(u8, rec.author.name, rec.committer.name) or !std.mem.eql(u8, rec.author.email, rec.committer.email)) try w.print(" Author: {s} <{s}>\n", .{ rec.author.name, rec.author.email });
    if (date) try w.print(" Date: {s}\n", .{try @import("log_date.zig").format(s.ctx, rec.author.date, .default)});
    if (stats) try display(s, try tree(s, if (rec.parents.len == 0) null else rec.parents[0]), s.idx, w, .{ .short = true, .summary = true });
}
pub fn clear(b: *Batch, names: []const Str) !void {
    for (names) |name| try b.state(name, null);
}
pub fn cleanMessage(s: *State, msg: Str) !Str {
    var out: std.Io.Writer.Allocating = .init(s.ctx.gpa);
    var lines = std.mem.splitScalar(u8, msg, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "#")) continue;
        try out.writer.print("{s}\n", .{line});
    }
    return fmt(s, "{s}\n", .{std.mem.trim(u8, out.written(), "\n")});
}
