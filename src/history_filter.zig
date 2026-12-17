const std = @import("std");
const mem = std.mem;
const log = @import("log.zig");
const refs = @import("refs.zig");
const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;
const Regex = @import("config_regex.zig").Regex;
const hist = @import("history.zig");
const eq = hist.eq;
const starts = hist.starts;
const Str = []const u8;
const Pattern = struct { kind: enum { author, committer, message }, text: Str, re: ?Regex = null };
const Marks = std.AutoHashMapUnmanaged(Oid, void);

fn date(v: Str) !u64 {
    const raw = mem.trimStart(u8, v, "@");
    return std.fmt.parseInt(u64, raw[0 .. mem.indexOfScalar(u8, raw, ' ') orelse raw.len], 10) catch @import("refs_date.zig").parse(v);
}

pub const Filter = struct {
    mailmap: @import("sign_mailmap.zig").Map = .{},
    patterns: std.ArrayList(Pattern) = .empty,
    fold: bool = false,
    mode: enum { basic, extended, fixed } = .basic,
    all: bool = false,
    invert: bool = false,
    since: u64 = 0,
    until: u64 = std.math.maxInt(u64),
    min: usize = 0,
    max: usize = std.math.maxInt(usize),
    paths: []const [:0]const u8 = &.{},
    full: bool = false,
    ancestry: bool = false,
    anchors: std.ArrayList(Str) = .empty,
    ancestors: Marks = .empty,
    left: Marks = .empty,
    children: bool = false,
    sides: bool = false,
    boundary: bool = false,

    pub fn option(f: *Filter, a: mem.Allocator, v: Str) !bool {
        if (starts(v, "--max-age=")) {
            f.since = try date(v[10..]);
        } else if (starts(v, "--min-age=")) {
            f.until = try date(v[10..]);
        } else if (eq(v, "--left-right")) {
            f.sides = true;
        } else if (eq(v, "--boundary")) {
            f.boundary = true;
        } else if (starts(v, "--ancestry-path=")) {
            f.ancestry = true;
            try f.anchors.append(a, v[16..]);
        } else if (eq(v, "--ancestry-path")) {
            f.ancestry = true;
        } else if (eq(v, "--full-history")) {
            f.full = true;
        } else if (eq(v, "-i") or eq(v, "--regexp-ignore-case")) {
            f.fold = true;
        } else if (eq(v, "-F") or eq(v, "--fixed-strings")) {
            f.mode = .fixed;
        } else if (eq(v, "-E") or eq(v, "--extended-regexp")) {
            f.mode = .extended;
        } else if (eq(v, "--basic-regexp")) {
            f.mode = .basic;
        } else if (eq(v, "--invert-grep")) {
            f.invert = true;
        } else if (eq(v, "--all-match")) {
            f.all = true;
        } else if (eq(v, "--merges")) {
            f.min = 2;
        } else if (eq(v, "--no-merges")) {
            f.max = 1;
        } else if (eq(v, "--no-min-parents") or starts(v, "--min-parents=-")) {
            f.min = 0;
        } else if (eq(v, "--no-max-parents") or starts(v, "--max-parents=-")) {
            f.max = std.math.maxInt(usize);
        } else if (starts(v, "--min-parents=")) {
            f.min = try std.fmt.parseInt(usize, v[14..], 10);
        } else if (starts(v, "--max-parents=")) {
            f.max = try std.fmt.parseInt(usize, v[14..], 10);
        } else if (starts(v, "--since=") or starts(v, "--after=")) {
            f.since = try date(v[8..]);
        } else if (starts(v, "--until=")) {
            f.until = try date(v[8..]);
        } else if (starts(v, "--before=")) {
            f.until = try date(v[9..]);
        } else if (starts(v, "--author=") or starts(v, "--committer=") or starts(v, "--grep=")) {
            try f.patterns.append(a, .{ .kind = if (starts(v, "--author=")) .author else if (starts(v, "--grep=")) .message else .committer, .text = v[mem.indexOfScalar(u8, v, '=').? + 1 ..] });
        } else return false;
        return true;
    }

    pub fn prepare(f: *Filter, r: *const Repo, tips: []const hist.Tip) !void {
        const a = r.gpa;
        for (f.patterns.items) |*p| {
            if (f.fold) p.text = try std.ascii.allocLowerString(a, p.text);
            if (f.mode == .fixed) continue;
            var buf: std.ArrayList(u8) = .empty;
            var escaped = false;
            for (p.text) |ch| {
                if (f.mode == .basic and mem.indexOfScalar(u8, "+?|(){}", ch) != null) {
                    if (escaped) _ = buf.pop() else try buf.append(a, '\\');
                }
                try buf.append(a, ch);
                escaped = ch == '\\' and !escaped;
            }
            p.re = try Regex.compile(a, buf.items);
        }
        var prior = log.Walker{ .repo = r };
        for (f.anchors.items) |name| {
            const id = try refs.peel(r, try refs.resolve(r, name, null), .commit);
            try prior.include(id);
            try f.ancestors.put(a, id, {});
        }
        var graph = log.Walker{ .repo = r };
        var lhs = log.Walker{ .repo = r };
        for (tips) |tip| {
            const id = refs.peel(r, tip.id, .commit) catch continue;
            if (tip.left) try lhs.include(id);
            if (f.ancestry) {
                if (tip.negative) {
                    if (f.anchors.items.len == 0) try f.ancestors.put(a, id, {});
                } else try graph.include(id);
            }
        }
        for (try lhs.walk(.{})) |rec| try f.left.put(a, rec.oid, {});
        if (f.ancestry) {
            for (try graph.walk(.{ .order = .date, .reverse = true })) |rec| {
                for (rec.parents) |p| if (f.ancestors.contains(p)) {
                    try f.ancestors.put(a, rec.oid, {});
                    break;
                };
            }
            for (try prior.walk(.{})) |rec| try f.ancestors.put(a, rec.oid, {});
        }
    }

    pub fn matches(f: *const Filter, r: *const Repo, rec: *const log.Record) !bool {
        if (rec.time < f.since or rec.time > f.until or rec.parents.len < f.min or rec.parents.len > f.max) return false;
        if (f.ancestry and !f.ancestors.contains(rec.oid)) return false;
        var required: u8 = 0;
        var found: u8 = 0;
        var total: usize = 0;
        var hits: usize = 0;
        for (f.patterns.items) |p| {
            const bit: u8 = switch (p.kind) {
                .author => 1,
                .committer => 2,
                .message => 4,
            };
            required |= bit;
            if (bit == 4) total += 1;
            var lines = mem.tokenizeScalar(u8, if (bit == 4) rec.message else rec.headers, '\n');
            while (lines.next()) |line| {
                var text = if (bit == 4) line else if (bit == 1 and starts(line, "author ")) line[7..] else if (bit == 2 and starts(line, "committer ")) line[10..] else continue;
                if (bit != 4 and f.mailmap.entries.items.len != 0) {
                    const who = f.mailmap.apply(if (bit == 1) rec.author else rec.committer);
                    text = try std.fmt.allocPrint(r.gpa, "{s} <{s}> {s}", .{ who.name, who.email, who.date });
                }
                const hay = if (f.fold) try std.ascii.allocLowerString(r.gpa, text) else text;
                if (if (p.re) |re| re.matches(hay) else mem.indexOf(u8, hay, p.text) != null) {
                    found |= bit;
                    if (bit == 4) hits += 1;
                    break;
                }
            }
        }
        if ((required & 3) != (found & 3)) return false;
        return total == 0 or (if (f.all) hits == total else hits > 0) != f.invert;
    }

    pub fn same(f: *const Filter, r: *const Repo, tree: Oid, base: ?Oid) !bool {
        for (f.paths) |spec| {
            const path = mem.trimEnd(u8, spec, "/");
            const x = refs.treePath(r, tree, path) catch |e| if (e == error.NotFound) null else return e;
            const y = if (base) |id| refs.treePath(r, id, path) catch |e| if (e == error.NotFound) null else return e else null;
            if (x) |oid| {
                if (y == null or !oid.eql(y.?)) return false;
            } else if (y != null) return false;
        }
        return true;
    }
};
