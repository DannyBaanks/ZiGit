//! Three-way notes merges operate on annotated object ids rather than
//! paths. A pending manual merge stores the clean subset in a commit.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;
const Args = @import("cmd_hist2.zig").Args;
const State = @import("cmd_index.zig").State;
const refs = @import("refs.zig");
const Oid = @import("object.zig").Oid;
const notes = @import("hist2_notes.zig");
const Notes = notes.Notes;
const merge = @import("merge.zig");
const hex = merge.hex;
const fmt = @import("checkout_branch.zig").fmt;
const Batch = @import("merge_store.zig").Batch;
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const Strategy = enum { manual, ours, theirs, @"union", cat_sort_uniq };
const partial = "NOTES_MERGE_PARTIAL";
const ref_file = "NOTES_MERGE_REF";
const work = "NOTES_MERGE_WORKTREE/";
fn same(a: ?Oid, b: ?Oid) bool {
    return if (a) |id| b != null and id.eql(b.?) else b == null;
}
fn set(s: *State, n: *Notes, k: Str, id: ?Oid) !void {
    if (id) |oid| try n.map.put(s.ctx.gpa, k, oid) else _ = n.map.remove(k);
}
fn less(_: void, x: Str, y: Str) bool {
    return mem.lessThan(u8, x, y);
}
fn combine(s: *State, ours: Str, theirs: Str, unique: bool) !Str {
    if (!unique) {
        if (ours.len == 0) return theirs;
        if (theirs.len == 0) return ours;
        return fmt(s, "{s}\n{s}", .{ ours, theirs });
    }
    const a = s.ctx.gpa;
    var lines: std.ArrayList(Str) = .empty;
    for ([_]Str{ ours, theirs }) |data| {
        var it = mem.tokenizeScalar(u8, data, '\n');
        while (it.next()) |line| try lines.append(a, line);
    }
    mem.sort(Str, lines.items, {}, less);
    var buf: std.Io.Writer.Allocating = .init(a);
    for (lines.items, 0..) |line, i| if (i == 0 or !eq(line, lines.items[i - 1])) try buf.writer.print("{s}\n", .{line});
    return buf.written();
}

fn finish(s: *State, batch: *Batch, abort: bool) !void {
    const raw = try merge.read(s, partial) orelse {
        if (abort) return;
        return s.fatal("failed to read ref " ++ partial, .{});
    };
    const ref = try merge.read(s, ref_file) orelse return error.MissingRef;
    if (!starts(ref, "ref: refs/notes/")) return error.InvalidRef;
    const name = mem.trimEnd(u8, ref[5..], "\n");
    if (!refs.valid(name, false, false)) return error.InvalidRef;
    const id = try Oid.parseHex(s.repo.algo, mem.trimEnd(u8, raw, "\n"));
    const rec = try @import("log.zig").Record.read(s.repo, id);
    if (rec.parents.len != 2) return error.BadCommit;
    var n = try Notes.from(s, name, id);
    var lines = mem.tokenizeScalar(u8, rec.message, '\n');
    while (lines.next()) |line| {
        if (!starts(line, "\t")) continue;
        const k = line[1..];
        _ = try Oid.parseHex(s.repo.algo, k);
        const path = fmt(s, work ++ "{s}", .{k});
        if (!abort) {
            const stat = s.repo.dir.statFile(s.ctx.io, path, .{ .follow_symlinks = false }) catch |e| if (e == error.FileNotFound) continue else return e;
            if (stat.kind != .file) return error.InvalidResolution;
            const data = try merge.read(s, path) orelse continue;
            try set(s, &n, k, try s.repo.writeObject(.blob, data));
        }
        try batch.state(path, null);
    }
    try batch.state(partial, null);
    try batch.state(ref_file, null);
    if (abort) return batch.finish("", &.{});
    const commit = try n.make(s, rec.parents, rec.message);
    try batch.finish(fmt(s, "notes: {s}", .{mem.sliceTo(rec.message, '\n')}), &.{.{ .name = name, .new = commit, .old = rec.parents[0] }});
}
pub fn run(s: *State, local: *Notes, args: Args) !void {
    const ctx = s.ctx;
    const a = ctx.gpa;
    var batch = Batch{ .s = s, .lock = undefined, .state_only = true, .atomic_refs = true };
    defer batch.deinit();
    var strategy = s.cfg.get("notes", "mergeStrategy") orelse "manual";
    var quiet = false;
    var remote_name: ?Str = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const v = args[i];
        if (eq(v, "--abort") or eq(v, "--commit")) return finish(s, &batch, eq(v, "--abort"));
        if (eq(v, "-q") or eq(v, "--quiet")) quiet = true else if (eq(v, "-v") or eq(v, "--verbose")) quiet = false else if (eq(v, "-s") or eq(v, "--strategy")) {
            i += 1;
            if (i >= args.len) return error.Usage;
            strategy = args[i];
        } else if (starts(v, "--strategy=")) strategy = v[11..] else if (starts(v, "-") or remote_name != null) return error.Usage else remote_name = try notes.expand(a, v);
    }
    const mode = std.meta.stringToEnum(Strategy, strategy) orelse return error.Usage;
    const remote = try Notes.load(s, remote_name orelse return error.Usage);
    const right = remote.tip orelse return;
    const message = fmt(s, "Merged notes from {s} into {s}", .{ remote.name, local.name });
    const left = local.tip orelse return local.publish(s, right, message);
    const bases = try @import("merge_base.zig").bases(s.repo, &.{ left, right }, .normal);
    const ancestor = if (bases.len > 0) bases[0] else null;
    if (same(ancestor, right)) {
        if (!quiet) try ctx.out.writeAll("Already up to date.\n");
        return;
    }
    if (same(ancestor, left)) {
        if (!quiet) try ctx.out.writeAll("Fast-forward\n");
        return local.publish(s, right, message);
    }
    const base = try Notes.from(s, "", ancestor);
    var all: std.StringHashMapUnmanaged(void) = .empty;
    for ([_]Notes{ remote, base }) |n| {
        var it = n.map.keyIterator();
        while (it.next()) |k| try all.put(a, k.*, {});
    }
    var keys: std.ArrayList(Str) = .empty;
    var it = all.keyIterator();
    while (it.next()) |k| try keys.append(a, k.*);
    mem.sort(Str, keys.items, {}, less);
    var conflicts: std.Io.Writer.Allocating = .init(a);
    for (keys.items) |k| {
        const l = local.map.get(k);
        const r = remote.map.get(k);
        const origin = base.map.get(k);
        if (same(origin, r) or same(l, r)) continue;
        if (same(origin, l)) {
            try set(s, local, k, r);
            continue;
        }
        const action: Str = switch (mode) {
            .ours => "Using local notes",
            .theirs => "Using remote notes",
            .@"union" => "Concatenating local and remote notes",
            .cat_sort_uniq => "Concatenating unique lines in local and remote notes",
            .manual => "Auto-merging notes",
        };
        if (!quiet) try ctx.out.print("{s} for {s}\n", .{ action, k });
        switch (mode) {
            .ours => {},
            .theirs => try set(s, local, k, r),
            .@"union", .cat_sort_uniq => {
                const data = try combine(s, try local.contents(s, k), try remote.contents(s, k), mode == .cat_sort_uniq);
                try set(s, local, k, try s.repo.writeObject(.blob, data));
            },
            .manual => {
                const result = try @import("merge_file.zig").merge(a, try local.contents(s, k), try base.contents(s, k), try remote.contents(s, k), .{ .labels = .{ local.name, "base", remote.name } });
                if (result.conflicts == 0) {
                    try set(s, local, k, try s.repo.writeObject(.blob, result.data));
                    continue;
                }
                if (try merge.read(s, partial) != null) return s.fatal("A notes merge is already in progress", .{});
                const path = fmt(s, work ++ "{s}", .{k});
                if (try merge.read(s, path) != null) return error.ExistingResolution;
                try batch.state(path, result.data);
                try ctx.out.print("CONFLICT ({s}): Merge conflict in notes for object {s}\n", .{ if (origin == null) @as(Str, "add/add") else "content", k });
                try conflicts.writer.print("\t{s}\n", .{k});
                _ = local.map.remove(k);
            },
        }
    }
    if (conflicts.written().len == 0) return local.publish(s, try local.make(s, &.{ left, right }, message), message);
    const id = try local.make(s, &.{ left, right }, fmt(s, "{s}\n\nConflicts:\n{s}", .{ message, conflicts.written() }));
    try batch.state(partial, fmt(s, "{s}\n", .{hex(s, id)}));
    try batch.state(ref_file, fmt(s, "ref: {s}\n", .{local.name}));
    try batch.finish("", &.{});
    try ctx.err.writeAll("Automatic notes merge failed. Fix conflicts in .git/NOTES_MERGE_WORKTREE and commit the result with 'git notes merge --commit', or abort the merge with 'git notes merge --abort'.\n");
    return error.Refused;
}
