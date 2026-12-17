//! merge-tree. Work in private indices, without acquiring a checkout batch.
const std = @import("std");
const mem = std.mem;
const ci = @import("cmd_index.zig");
const State = ci.State;
const Args = @import("cmd_hist2.zig").Args;
const Str = []const u8;
const branch = @import("checkout_branch.zig");
const co = @import("cmd_checkout.zig");
const diff = @import("diff.zig");
const merge = @import("merge.zig");
const refs = @import("refs.zig");
const Oid = @import("object.zig").Oid;
const Entry = @import("index.zig").Entry;
const Index = @import("index.zig").Index;
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const fmt = branch.fmt;
const usage = "git merge-tree [--write-tree] [<options>] <branch1> <branch2>\n" ++
    "   or: git merge-tree [--trivial-merge] <base-tree> <branch1> <branch2>\n\n" ++
    "    --write-tree          do a real merge instead of a trivial merge\n" ++
    "    --trivial-merge       do a trivial merge only\n" ++
    "    --[no-]messages       also show informational/conflict messages\n" ++
    "    -z                    separate paths with the NUL character\n" ++
    "    --name-only           list filenames without modes/oids/stages\n" ++
    "    --allow-unrelated-histories\n" ++
    "                          allow merging unrelated histories\n" ++
    "    --stdin               perform multiple merges, one per line of input\n" ++
    "    --[no-]merge-base <commit>\n" ++
    "                          specify a merge-base for the merge\n" ++
    "    -X, --[no-]strategy-option <option=value>\n" ++
    "                          option for selected merge strategy\n";

const Options = struct {
    nul: bool = false,
    names: bool = false,
    messages: ?bool = null,
    unrelated: bool = false,
    stdin: bool = false,
    base: ?Str = null,
    favor: merge.Favor = .normal,
};

pub fn run(s: *State, args: Args) !void {
    var o = Options{};
    var real: ?bool = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const v = args[i];
        if (!starts(v, "-")) break;
        if (eq(v, "--git-completion-helper-all")) return s.ctx.out.writeAll("--write-tree --trivial-merge --messages --name-only --allow-unrelated-histories --stdin --merge-base= --strategy-option= --no-messages -- --no-merge-base --no-strategy-option\n");
        if (eq(v, "--trivial-merge")) {
            real = false;
            continue;
        }
        if (eq(v, "--write-tree")) {
            real = true;
            continue;
        }
        if (real == false) return s.fatal("--trivial-merge is incompatible with all other options", .{});
        if (eq(v, "--")) {
            i += 1;
            break;
        }
        if (eq(v, "--messages")) {
            o.messages = true;
        } else if (eq(v, "--no-messages")) {
            o.messages = false;
        } else if (eq(v, "--name-only")) {
            o.names = true;
        } else if (eq(v, "--stdin")) {
            o.stdin = true;
            o.nul = true;
        } else if (eq(v, "-z")) {
            o.nul = true;
        } else if (eq(v, "--allow-unrelated-histories")) {
            o.unrelated = true;
        } else if (eq(v, "--no-merge-base")) {
            o.base = null;
        } else if (eq(v, "--no-strategy-option")) {
            o.favor = .normal;
        } else if (starts(v, "--merge-base=")) {
            o.base = v[13..];
        } else if (eq(v, "--merge-base")) {
            i += 1;
            if (i == args.len) s.ctx.usage(usage);
            o.base = args[i];
        } else if (starts(v, "-X") or eq(v, "--strategy-option") or starts(v, "--strategy-option=")) {
            const opt = if (eq(v, "-X") or eq(v, "--strategy-option")) blk: {
                i += 1;
                if (i == args.len) s.ctx.usage(usage);
                break :blk args[i];
            } else if (starts(v, "-X")) v[2..] else v[18..];
            if (eq(opt, "ours")) o.favor = .ours else if (eq(opt, "theirs")) o.favor = .theirs else return s.fatal("unknown strategy option: -X{s}", .{opt});
        } else {
            try s.ctx.err.print("error: unknown option `{s}'\n", .{mem.trimStart(u8, v, "-")});
            s.ctx.usage(usage);
        }
    }
    const names = args[i..];
    if (o.stdin) {
        if (o.base != null) return s.fatal("--merge-base is incompatible with --stdin", .{});
        if (names.len != 0) s.ctx.usage(usage);
        var lines = mem.splitScalar(u8, s.ctx.readStdin(), '\n');
        while (lines.next()) |line| {
            if (line.len == 0 and lines.peek() == null) break;
            var words = mem.tokenizeScalar(u8, line, ' ');
            var parts: [4]Str = undefined;
            var n: usize = 0;
            while (words.next()) |word| {
                if (n < 4) parts[n] = word;
                n += 1;
            }
            if (n != 2 and (n != 4 or !eq(parts[1], "--"))) return s.fatal("malformed input line: '{s}'.", .{line});
            o.base = if (n == 4) parts[0] else null;
            _ = try write(s, o, parts[n - 2], parts[n - 1]);
        }
        return;
    }
    if (!(real orelse (names.len != 3))) {
        if (names.len != 3) s.ctx.usage(usage);
        if (o.messages != null or o.names or o.nul or o.base != null or o.unrelated or o.favor != .normal) return s.fatal("--trivial-merge is incompatible with all other options", .{});
        return trivial(s, names);
    }
    if (names.len != 2) s.ctx.usage(usage);
    if (try write(s, o, names[0], names[1])) return error.Refused;
}

fn commit(s: *State, name: Str) !Oid {
    return branch.commit(s, name) catch {
        try s.ctx.err.print("merge-tree: {s} - not something we can merge\n", .{name});
        return error.Refused;
    };
}
fn directory(s: *State, idx: Index, path: Str) bool {
    const prefix = fmt(s, "{s}/", .{path});
    const i = idx.lower(prefix);
    return i < idx.entries.items.len and starts(idx.entries.items[i].path, prefix);
}
fn before(_: void, a: merge.Notice, b: merge.Notice) bool {
    if (!eq(a.path, b.path)) return mem.lessThan(u8, a.path, b.path);
    if (a.other != null and b.other != null and eq(a.kind, b.kind)) return mem.lessThan(u8, a.other.?, b.other.?);
    return false;
}
const Forced = struct { path: Str, side: ?usize = null, base: ?Entry = null };
const Change = @import("diff_output.zig").Change;

// Merge edits to the same original file before resolving collisions at its
// destination. A split rename can put the same merged blob in both stages.
fn mergeEdits(s: *State, orig: *Entry, x: *Entry, y: *Entry, labels: [3]Str, notices: *merge.Notices) !Oid {
    if (orig.oid.eql(x.oid)) return y.oid;
    if (orig.oid.eql(y.oid) or x.oid.eql(y.oid)) return x.oid;
    const path = orig.path;
    const a = s.ctx.gpa;
    try notices.append(a, .{ .path = path, .kind = "Auto-merging", .text = fmt(s, "Auto-merging {s}\n", .{path}) });
    const result = try @import("merge_file.zig").merge(a, try blob(s, x), try blob(s, orig), try blob(s, y), .{
        .labels = .{ fmt(s, "{s}:{s}", .{ labels[0], x.path }), fmt(s, "{s}:{s}", .{ labels[1], orig.path }), fmt(s, "{s}:{s}", .{ labels[2], y.path }) },
        .size = 8,
        .algorithm = .{ .algorithm = .histogram },
    });
    return s.repo.writeObject(.blob, result.data);
}

// Only infer directory moves with a single destination and no remaining
// paths under the original directory.
fn followDirectory(s: *State, other: Index, path: Str, moves: []const Change) ?Str {
    const parent = std.fs.path.dirname(path) orelse return null;
    if (directory(s, other, parent)) return null;
    var new: ?Str = null;
    for (moves) |m| {
        if (m.move != .rename or !eq(std.fs.path.dirname(m.old.path) orelse "", parent)) continue;
        const target = std.fs.path.dirname(m.new.path) orelse return null;
        if (new != null and !eq(new.?, target)) return null;
        new = target;
    }
    return fmt(s, "{s}{s}", .{ new orelse return null, path[parent.len..] });
}

fn renames(s: *State, sets: *[3]Index, labels: [3]Str, notices: *merge.Notices, forced: *std.ArrayList(Forced)) !void {
    const a = s.ctx.gpa;
    const base = &sets[1];
    const out = @import("diff_output.zig").Output{ .a = a, .repo = s.repo, .w = s.ctx.out };
    const moves = [2][]const Change{ try merge.moves(s, base.*, sets[0], out), try merge.moves(s, base.*, sets[2], out) };
    for ([_]usize{ 0, 2 }, 0..) |k, j| {
        const side = &sets[k];
        const other = &sets[2 - k];
        for (moves[j]) |m| {
            if (m.move != .rename) continue;
            const src = m.old.path;
            var dst = m.new.path;
            const old = base.find(src) orelse continue;
            if (side.find(dst) == null) continue;
            if (followDirectory(s, other.*, dst, moves[1 - j])) |new| {
                if (side.find(new) == null and other.find(new) == null and base.find(new) == null) {
                    try merge.relocate(s, side, dst, new);
                    try notices.append(a, .{ .path = new, .other = dst, .kind = "CONFLICT (directory rename suggested)", .text = fmt(s, "CONFLICT (file location): {s} renamed to {s} in {s}, inside a directory that was renamed in {s}, suggesting it should perhaps be moved to {s}.\n", .{ src, dst, labels[k], labels[2 - k], new }) });
                    dst = new;
                }
            }
            const moved = side.find(dst).?;
            if (other.find(src)) |file| {
                if (other.find(dst) == null) continue;
                moved.oid = try mergeEdits(s, old, if (k == 0) moved else file, if (k == 0) file else moved, labels, notices);
                _ = base.remove(src);
                _ = other.remove(src);
                continue;
            }
            for (moves[1 - j]) |x| {
                if (x.move != .rename or !eq(x.old.path, src)) continue;
                const dest = x.new.path;
                if (k == 2 or eq(dest, dst)) break;
                const twin = other.find(dest) orelse break;
                const result = try mergeEdits(s, old, moved, twin, labels, notices);
                moved.oid = result;
                twin.oid = result;
                try notices.append(a, .{ .path = src, .other = dst, .third = dest, .kind = "CONFLICT (rename/rename)", .text = fmt(s, "CONFLICT (rename/rename): {s} renamed to {s} in {s} and to {s} in {s}.\n", .{ src, dst, labels[k], dest, labels[2 - k] }) });
                try forced.append(a, .{ .path = src, .base = old.* });
                if (other.find(dst) == null) try forced.append(a, .{ .path = dst, .side = k });
                if (side.find(dest) == null) try forced.append(a, .{ .path = dest, .side = 2 - k });
                _ = base.remove(src);
                break;
            } else {
                try notices.append(a, .{ .path = dst, .other = src, .kind = "CONFLICT (rename/delete)", .text = fmt(s, "CONFLICT (rename/delete): {s} renamed to {s} in {s}, but deleted in {s}.\n", .{ src, dst, labels[k], labels[2 - k] }) });
                if (other.find(dst) != null) continue;
                if (co.same(old, moved)) {
                    try forced.append(a, .{ .path = dst, .side = k, .base = old.* });
                    _ = base.remove(src);
                } else try merge.relocate(s, base, src, dst);
            }
        }
    }
}

fn collisions(s: *State, sets: *[3]Index, labels: [3]Str, notices: *merge.Notices) ![]Forced {
    const a = s.ctx.gpa;
    var forced: std.ArrayList(Forced) = .empty;
    const base = &sets[1];
    if (refs.boolean(s.cfg.get("merge", "renames"), true)) try renames(s, sets, labels, notices, &forced);
    for ([_]usize{ 0, 2 }) |k| {
        const side = &sets[k];
        const other = sets[2 - k];
        for (try co.unionPaths(s, &.{side.*})) |p| {
            const types = if (other.find(p)) |right| (right.stat.mode >> 12 != side.find(p).?.stat.mode >> 12 and base.find(p) == null) else false;
            if (types) {
                if (side.find(p).?.stat.mode >> 12 != 8) continue;
            } else if (!directory(s, other, p) or co.same(side.find(p), base.find(p))) continue;
            const suffix = try mem.replaceOwned(u8, a, labels[k], "/", "_");
            var dest = fmt(s, "{s}~{s}", .{ p, suffix });
            var n: usize = 0;
            while (side.find(dest) != null or other.find(dest) != null or base.find(dest) != null or directory(s, other, dest) or directory(s, side.*, dest)) : (n += 1) dest = fmt(s, "{s}~{s}_{d}", .{ p, suffix, n });
            if (types) {
                try notices.append(a, .{ .path = p, .other = dest, .kind = "CONFLICT (distinct modes)", .text = fmt(s, "CONFLICT (distinct types): {s} had different types on each side; renamed one of them so each can be recorded somewhere.\n", .{p}) });
                try forced.append(a, .{ .path = p, .side = 2 - k });
            } else try notices.append(a, .{ .path = dest, .other = p, .kind = "CONFLICT (file/directory)", .text = fmt(s, "CONFLICT (file/directory): directory in the way of {s} from {s}; moving it to {s} instead.\n", .{ p, labels[k], dest }) });
            try merge.relocate(s, side, p, dest);
            if (base.find(p) != null) try merge.relocate(s, base, p, dest) else try forced.append(a, .{ .path = dest, .side = k, .base = null });
        }
    }
    return forced.items;
}
fn write(state: *State, o: Options, left: Str, right: Str) !bool {
    var scratch = state.*;
    const s = &scratch;
    const w = s.ctx.out;
    const x = try commit(s, left);
    const y = try commit(s, right);
    const ancestor: ?Oid = if (o.base) |name| branch.commit(s, name) catch return s.fatal("could not lookup commit '{s}'", .{name}) else blk: {
        const ids = try @import("merge_base.zig").bases(s.repo, &.{ x, y }, .normal);
        if (ids.len != 0) break :blk ids[0];
        if (!o.unrelated) return s.fatal("refusing to merge unrelated histories", .{});
        break :blk null;
    };
    var sets = [3]Index{ try merge.tree(s, x), try merge.tree(s, ancestor), try merge.tree(s, y) };
    const labels = [3]Str{ left, if (ancestor) |id| branch.short(s, id) else "empty tree", right };
    var notices: merge.Notices = .empty;
    const extra = try collisions(s, &sets, labels, &notices);
    const result = try merge.applyTo(s, null, sets[1], sets[0], sets[2], labels, o.favor, &notices);
    for (extra) |item| {
        _ = s.idx.remove(item.path);
        if (item.base) |b| {
            var orig = b;
            orig.path = item.path;
            orig.stage = 1;
            try s.idx.put(s.ctx.gpa, orig);
        }
        const side = item.side orelse continue;
        var file = (sets[side].find(item.path) orelse continue).*;
        file.stage = if (side == 0) 2 else 3;
        try s.idx.put(s.ctx.gpa, file);
    }
    const conflict = extra.len != 0 or result.paths.len != 0;
    const delim: u8 = if (o.nul) 0 else '\n';
    if (o.stdin) try w.writeAll(if (conflict) "0\x00" else "1\x00");
    try w.print("{s}{c}", .{ merge.hex(s, result.auto), delim });
    var prev: Str = "";
    for (s.idx.entries.items) |e| {
        if (e.stage == 0 or (o.names and eq(e.path, prev))) continue;
        prev = e.path;
        if (!o.names) try w.print("{o:0>6} {s} {d}\t", .{ e.stat.mode, merge.hex(s, e.oid), e.stage });
        if (o.nul) try w.writeAll(e.path) else try ci.quoted(w, e.path, refs.boolean(s.cfg.get("core", "quotepath"), true));
        try w.writeByte(delim);
    }
    if (o.messages orelse conflict) {
        try w.writeByte(delim);
        mem.sort(merge.Notice, notices.items, {}, before);
        for (notices.items) |msg| {
            if (o.nul) {
                try w.print("{d}\x00{s}\x00", .{ @as(u8, if (msg.third != null) 3 else if (msg.other == null) 1 else 2), msg.path });
                if (msg.other) |p| try w.print("{s}\x00", .{p});
                if (msg.third) |p| try w.print("{s}\x00", .{p});
                try w.print("{s}\x00", .{msg.kind});
            }
            try w.writeAll(msg.text);
            if (o.nul) try w.writeByte(0);
        }
    }
    if (o.stdin) try w.writeByte(0);
    return conflict;
}
fn blob(s: *State, e: ?*Entry) !Str {
    if (e) |file| return (try s.repo.readObject(&file.oid)).data;
    return "";
}
fn trivial(s: *State, names: Args) !void {
    var sets: [3]Index = undefined;
    for (names, 0..) |name, i| {
        const oid = refs.resolve(s.repo, name, null) catch return s.fatal("unknown rev {s}", .{name});
        sets[i] = try merge.tree(s, oid);
    }
    const w = s.ctx.out;
    for (try co.unionPaths(s, &sets)) |path| {
        const b = sets[0].find(path);
        const x = sets[1].find(path);
        const y = sets[2].find(path);
        if (co.same(x, y) or co.same(b, y)) continue;
        const merged = co.same(x, b) and b != null and y != null;
        const title: Str = if (merged) "merged" else if (b == null) (if (x == null) "added in remote" else "added in both") else if (x == null) "removed in local" else if (y == null) "removed in remote" else "changed in both";
        try w.print("{s}\n", .{title});
        const values = if (merged) [3]?*Entry{ y, x, null } else [3]?*Entry{ b, x, y };
        for (values, [_]Str{ if (merged) "result" else "base  ", "our   ", "their " }) |entry, label| if (entry) |e| {
            try w.print("  {s} {o:0>6} {s} {s}\n", .{ label, e.stat.mode, merge.hex(s, e.oid), path });
        };
        const a = s.ctx.gpa;
        if (x == null and b != null) continue;
        const old = try blob(s, x);
        const new = try blob(s, y);
        const data = if (x == null or y == null or merged) new else (try @import("merge_file.zig").merge(a, old, try blob(s, b), new, .{ .labels = .{ ".our", ".base", ".their" } })).data;
        try (try diff.compare(a, old, data, .{})).unified(w, .{});
    }
}
