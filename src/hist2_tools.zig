//! History commands operating on revision ranges, tag objects and FETCH_HEAD.
const std = @import("std");
const mem = std.mem;
const State = @import("cmd_index.zig").State;
const Args = @import("cmd_hist2.zig").Args;
const Str = []const u8;
const branch = @import("checkout_branch.zig");
const co = @import("cmd_checkout.zig");
const diff = @import("diff.zig");
const log = @import("log.zig");
const refs = @import("refs.zig");
const object = @import("object.zig");
const Oid = object.Oid;
const merge = @import("merge.zig");
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const fmt = branch.fmt;

pub fn whatchanged(s: *State, args: Args) !void {
    var forward: std.ArrayList([:0]const u8) = .empty;
    const a = s.ctx.gpa;
    var raw = true;
    for (args) |v| {
        if (eq(v, "--")) break;
        for ([_]Str{ "--stat", "--shortstat", "--numstat", "--name-only", "--name-status", "-p", "--patch", "--raw", "--summary" }) |flag| {
            if (eq(v, flag)) raw = false;
        }
    }
    try forward.append(a, "--no-merges");
    if (raw) try forward.append(a, "--raw");
    try forward.appendSlice(a, args);
    @import("cmd_log.zig").run(s.ctx, forward.items, false);
}

fn upstream(s: *State) !?Str {
    const section = fmt(s, "branch.{s}", .{try branch.current(s) orelse return null});
    const dst = s.cfg.get(section, "merge") orelse return null;
    const remote = s.cfg.get(section, "remote") orelse "origin";
    if (eq(remote, ".")) return dst;
    if (!starts(dst, "refs/heads/")) return null;
    return fmt(s, "refs/remotes/{s}/{s}", .{ remote, dst[11..] });
}

fn compact(h: *std.crypto.hash.Sha1, text: Str) void {
    for (text) |c| if (!std.ascii.isWhitespace(c)) h.update(&.{c});
}

// Private equivalence key, not an externally displayed patch-id. Ignore hunk
// positions and whitespace but retain context, path, mode and binary identity.
fn patchKey(s: *State, rec: *const log.Record) ![20]u8 {
    const a = s.ctx.gpa;
    const before = try merge.tree(s, if (rec.parents.len == 0) null else rec.parents[0]);
    const after = try merge.tree(s, rec.tree);
    var h = std.crypto.hash.Sha1.init(.{});
    for (try co.unionPaths(s, &.{ before, after })) |path| {
        const old = before.find(path);
        const new = after.find(path);
        if (co.same(old, new)) continue;
        compact(&h, path);
        var data: [2]Str = .{ "", "" };
        var bin = false;
        for ([_]?*@import("index.zig").Entry{ old, new }, 0..) |entry, i| {
            const mode = if (entry) |e| e.stat.mode else 0;
            h.update(mem.asBytes(&mode));
            if (entry) |e| {
                if (mode == 0o160000) {
                    bin = true;
                    continue;
                }
                data[i] = (try s.repo.readObject(&e.oid)).data;
                bin = bin or diff.binary(data[i]);
            }
        }
        if (bin) {
            if (old) |e| h.update(merge.hex(s, e.oid));
            if (new) |e| h.update(merge.hex(s, e.oid));
            continue;
        }
        var out: std.Io.Writer.Allocating = .init(a);
        try (try diff.compare(a, data[0], data[1], .{})).unified(&out.writer, .{});
        var lines = mem.splitScalar(u8, out.written(), '\n');
        while (lines.next()) |line| {
            if (!starts(line, "@@") and !starts(line, "\\ ")) compact(&h, line);
        }
    }
    return h.finalResult();
}
pub fn cherry(s: *State, args: Args) !void {
    const usage = "git cherry [-v] [<upstream> [<head> [<limit>]]]\n\n    --[no-]abbrev[=<n>]   use <n> digits to display object names\n    -v, --[no-]verbose    be verbose\n";
    var verbose = false;
    var width: usize = 64;
    var names: [3]Str = .{ "", "HEAD", "" };
    var n: usize = 0;
    for (args) |v| {
        if (eq(v, "-v") or eq(v, "--verbose")) {
            verbose = true;
        } else if (eq(v, "--no-verbose")) {
            verbose = false;
        } else if (eq(v, "--abbrev")) {
            width = @import("pack_store.zig").autoWidth(s.repo);
        } else if (eq(v, "--no-abbrev")) {
            width = 64;
        } else if (starts(v, "--abbrev=")) {
            width = try std.fmt.parseInt(usize, v[9..], 10);
        } else if (starts(v, "-") or n == 3) s.ctx.usage(usage) else {
            names[n] = v;
            n += 1;
        }
    }
    if (n == 0) names[0] = try upstream(s) orelse {
        try s.ctx.err.writeAll("Could not find a tracked remote branch, please specify <upstream> manually.\n");
        s.ctx.usage(usage);
    };
    var ids: [3]Oid = undefined;
    for (names[0..@max(n, 2)], 0..) |name, i| ids[i] = branch.commit(s, name) catch return s.fatal("unknown commit {s}", .{name});
    var other = log.Walker{ .repo = s.repo };
    try other.include(ids[0]);
    try other.exclude(ids[1]);
    var patches: std.AutoHashMapUnmanaged([20]u8, void) = .empty;
    for (try other.walk(.{ .merges = false })) |rec| try patches.put(s.ctx.gpa, try patchKey(s, rec), {});
    var walk = log.Walker{ .repo = s.repo };
    try walk.include(ids[1]);
    try walk.exclude(ids[0]);
    if (n == 3) try walk.exclude(ids[2]);
    for (try walk.walk(.{ .reverse = true, .merges = false })) |rec| {
        const found = patches.count() != 0 and patches.contains(try patchKey(s, rec));
        var buf: [64]u8 = undefined;
        try s.ctx.out.print("{c} {s}", .{ @as(u8, if (found) '-' else '+'), refs.abbrev(s.repo, rec.oid, width, &buf) });
        if (verbose) try s.ctx.out.print(" {s}", .{(try log.Message.parse(s.ctx.gpa, rec.message)).subject});
        try s.ctx.out.writeByte('\n');
    }
}

fn tagError(s: *State, reason: Str) error{Reported} {
    s.ctx.err.print("error: tag input does not pass fsck: {s}\n", .{reason}) catch {};
    return s.fatal("tag on stdin did not pass our strict fsck check", .{});
}
fn tagWarning(s: *State, strict: bool, reason: Str) !void {
    const severity = s.cfg.get("fsck", mem.sliceTo(reason, ':')) orelse "warn";
    if (eq(severity, "ignore")) return;
    if (strict or eq(severity, "error")) return tagError(s, reason);
    try s.ctx.err.print("warning: tag input does not pass fsck: {s}\n", .{reason});
}
fn tagIdentError(s: *State, who: Str) error{Reported} {
    const prefix = ": invalid author/committer line - ";
    const lt = mem.indexOfScalar(u8, who, '<') orelse return tagError(s, "missingEmail" ++ prefix ++ "missing email");
    if (lt == 0 or who[lt - 1] != ' ') return tagError(s, "missingSpaceBeforeEmail" ++ prefix ++ "missing space before email");
    const end = mem.indexOfScalarPos(u8, who, lt, '>') orelse return tagError(s, "badEmail" ++ prefix ++ "bad email");
    if (!starts(who[end + 1 ..], " ")) return tagError(s, "missingSpaceBeforeDate" ++ prefix ++ "missing space before date");
    const date = mem.sliceTo(who[end + 2 ..], ' ');
    _ = std.fmt.parseInt(u64, date, 10) catch return tagError(s, "badDate" ++ prefix ++ "bad date");
    if (date.len > 1 and date[0] == '0') return tagError(s, "zeroPaddedDate" ++ prefix ++ "zero-padded date");
    return tagError(s, "badTimezone" ++ prefix ++ "bad time zone");
}
pub fn mktag(s: *State, args: Args) !void {
    var strict = true;
    for (args) |v| {
        if (eq(v, "--no-strict")) strict = false else if (eq(v, "--strict")) strict = true else return error.Usage;
    }
    const data = s.ctx.readStdin();
    var lines = mem.splitScalar(u8, data, '\n');
    const first = lines.next().?;
    if (!starts(first, "object ")) return tagError(s, "missingObject: invalid format - expected 'object' line");
    const id = Oid.parseHex(s.repo.algo, first[7..]) catch return tagError(s, "badObjectSha1: invalid 'object' line format - bad sha1");
    const ty = lines.next() orelse "";
    if (!starts(ty, "type ")) return tagError(s, "missingTypeEntry: invalid format - expected 'type' line");
    const kind = object.Kind.parse(ty[5..]) orelse return tagError(s, "badType: invalid 'type' value");
    const tag = lines.next() orelse "";
    if (!starts(tag, "tag ")) return tagError(s, "missingTagEntry: invalid format - expected 'tag' line");
    if (!refs.valid(fmt(s, "refs/tags/{s}", .{tag[4..]}), false, false)) try tagWarning(s, strict, fmt(s, "badTagName: invalid 'tag' name: {s}", .{tag[4..]}));
    const who = lines.next() orelse "";
    if (!starts(who, "tagger ")) {
        try tagWarning(s, strict, "missingTaggerEntry: invalid format - expected 'tagger' line");
    } else {
        @import("commit.zig").validateIdent(who[7..]) catch return tagIdentError(s, who[7..]);
        if (!eq(lines.next() orelse "", "")) try tagWarning(s, strict, "extraHeaderEntry: invalid format - extra header(s) after 'tagger'");
    }
    const obj = s.repo.readObject(&id) catch return s.fatal("could not read tagged object '{s}'", .{first[7..]});
    if (obj.kind != kind) return s.fatal("object '{s}' tagged as '{t}', but is a '{t}' type", .{ first[7..], kind, obj.kind });
    try s.ctx.out.print("{s}\n", .{merge.hex(s, try s.repo.writeObject(.tag, data))});
}

const Source = struct {
    id: Oid,
    kind: Str,
    name: Str,
    remote: Str,
    label: Str,
    note: Str,
};
fn parseSource(s: *State, line: Str) !?Source {
    const n = s.repo.algo.hexLen();
    if (line.len <= n + 2 or line[n] != '\t') return error.Invalid;
    const id = Oid.parseHex(s.repo.algo, line[0..n]) catch return error.Invalid;
    if (starts(line[n + 1 ..], "not-for-merge\t")) return null;
    if (line[n + 1] != '\t') return error.Invalid;
    const commit = refs.peel(s.repo, id, .commit) catch return null;
    const text = line[n + 2 ..];
    const of = mem.indexOf(u8, text, " of ") orelse text.len;
    const remote = if (of == text.len) "." else text[of + 4 ..];
    var name = text[0..of];
    var kind: Str = "";
    for ([_]Str{ "branch", "tag", "remote-tracking branch" }) |k| {
        if (starts(name, k) and name.len > k.len and name[k.len] == ' ') {
            name = name[k.len + 1 ..];
            kind = k;
            break;
        }
    }
    if (eq(name, "HEAD")) kind = "commit";
    var label = if (eq(name, "HEAD")) remote else if (eq(kind, "tag")) text[0..of] else if (eq(remote, ".")) mem.trim(u8, name, "'") else name;
    if (!eq(remote, ".") and !eq(name, "HEAD")) label = fmt(s, "{s} of {s}", .{ label, remote });
    var note: Str = "";
    if (!id.eql(commit)) {
        const tag = try s.repo.readObject(&id);
        if (mem.indexOf(u8, tag.data, "\n\n")) |end| note = mem.trimEnd(u8, tag.data[end + 2 ..], "\n");
    }
    return .{ .id = commit, .kind = kind, .name = name, .remote = remote, .label = label, .note = note };
}
fn suppressDest(s: *State, name: Str) !bool {
    var omit: ?bool = null;
    for (s.cfg.entries.items) |e| {
        if (!std.ascii.eqlIgnoreCase(e.section, "merge") or !std.ascii.eqlIgnoreCase(e.key, "suppressdest")) continue;
        if (e.value.len == 0) omit = false else omit = (omit orelse false) or (try @import("history.zig").glob(s.ctx.gpa, e.value)).matches(name);
    }
    return omit orelse (eq(name, "master") or eq(name, "main"));
}
fn heading(s: *State, items: []const Source, dest: Str) !void {
    const w = s.ctx.out;
    if (items.len == 0) return;
    try w.writeAll("Merge ");
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (items) |src| {
        if (seen.contains(src.remote)) continue;
        if (seen.count() != 0) try w.writeAll("; ");
        try seen.put(s.ctx.gpa, src.remote, {});
        var first = true;
        for ([_]Str{ "branch", "remote-tracking branch", "tag", "commit", "" }) |kind| {
            var names: std.ArrayList(Str) = .empty;
            for (items) |entry| if (eq(src.remote, entry.remote) and eq(kind, entry.kind)) try names.append(s.ctx.gpa, entry.name);
            if (names.items.len == 0) continue;
            if (!first) try w.writeAll(", ");
            first = false;
            if (kind.len != 0) try w.print("{s}{s} ", .{ kind, if (names.items.len == 1) "" else if (mem.endsWith(u8, kind, "branch")) "es" else "s" });
            for (names.items, 0..) |name, i| {
                if (i > 0) try w.writeAll(if (i + 1 == names.items.len) " and " else ", ");
                try w.writeAll(name);
            }
        }
        if (!eq(src.remote, ".")) try w.print(" of {s}", .{src.remote});
    }
    if (!try suppressDest(s, dest)) try w.print(" into {s}", .{dest});
    try w.writeByte('\n');
}
fn logSize(value: Str) usize {
    return std.fmt.parseInt(usize, value, 10) catch if (refs.boolean(value, false)) 20 else 0;
}
pub fn fmtMerge(s: *State, args: Args) !void {
    const a = s.ctx.gpa;
    var limit = logSize(s.cfg.get("merge", "log") orelse s.cfg.get("merge", "summary") orelse "0");
    var path: Str = "-";
    var message: ?Str = null;
    var dest = try branch.current(s) orelse "HEAD";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const v = args[i];
        if (eq(v, "--log") or eq(v, "--summary")) {
            limit = 20;
            continue;
        }
        if (eq(v, "--no-log") or eq(v, "--no-summary")) {
            limit = 0;
            continue;
        }
        if (starts(v, "--log=")) {
            limit = logSize(v[6..]);
            continue;
        }
        const key = mem.sliceTo(v, '=');
        const val = if (key.len < v.len) v[key.len + 1 ..] else blk: {
            i += 1;
            if (i >= args.len) return error.Usage;
            break :blk args[i];
        };
        if (eq(key, "-m") or eq(key, "--message")) message = val else if (eq(key, "-F") or eq(key, "--file")) path = val else if (eq(key, "--into-name")) dest = val else return error.Usage;
    }
    const data = if (eq(path, "-")) s.ctx.readStdin() else try std.Io.Dir.cwd().readFileAlloc(s.ctx.io, path, a, .unlimited);
    const head = branch.commit(s, "HEAD") catch null;
    var ids: std.ArrayList(Oid) = .empty;
    if (head) |id| try ids.append(a, id);
    var sources: std.ArrayList(Source) = .empty;
    var lines = mem.splitScalar(u8, data, '\n');
    var num: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 and lines.peek() == null) break;
        num += 1;
        const src = parseSource(s, line) catch return s.fatal("error in line {d}: {s}", .{ num, line });
        if (src) |item| {
            try sources.append(a, item);
            try ids.append(a, item.id);
        }
    }
    const tips = try @import("merge_base.zig").bases(s.repo, ids.items, .independent);
    var selected: std.ArrayList(Source) = .empty;
    for (sources.items) |src| {
        for (tips) |tip| if (src.id.eql(tip)) {
            try selected.append(a, src);
            break;
        };
    }
    const w = s.ctx.out;
    if (message) |m| try w.print("{s}\n", .{mem.trimEnd(u8, m, "\n")}) else try heading(s, selected.items, dest);
    for (selected.items) |src| if (src.note.len > 0) try w.print("\n{s}\n", .{src.note});
    if (limit == 0) return;
    for (selected.items) |src| {
        var walk = log.Walker{ .repo = s.repo };
        try walk.include(src.id);
        if (head) |id| try walk.exclude(id);
        const records = try walk.walk(.{ .merges = false });
        try w.print("\n* {s}:", .{src.label});
        if (records.len > limit) try w.print(" ({d} commits)", .{records.len});
        try w.writeByte('\n');
        for (records[0..@min(records.len, limit)]) |rec| try w.print("  {s}\n", .{(try log.Message.parse(a, rec.message)).subject});
        if (records.len > limit) try w.writeAll("  ...\n");
    }
}
