//! Revision sets retain symbolic spellings for rev-parse and side information
//! for the walker. A symmetric difference subtracts every best common base.
const std = @import("std");
const mem = std.mem;
const refs = @import("refs.zig");
const log = @import("log.zig");
const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;
const Str = []const u8;
pub fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}
pub fn starts(a: Str, b: Str) bool {
    return mem.startsWith(u8, a, b);
}

pub fn glob(a: mem.Allocator, pattern: Str) !@import("config_regex.zig").Regex {
    var buf: std.ArrayList(u8) = .empty;
    try buf.append(a, '^');
    var class = false;
    for (pattern, 0..) |ch, i| {
        if (class) {
            try buf.append(a, if (ch == '!' and pattern[i - 1] == '[') '^' else ch);
            if (ch == ']') class = false;
        } else switch (ch) {
            '*' => try buf.appendSlice(a, ".*"),
            '?' => try buf.append(a, '.'),
            else => {
                class = ch == '[';
                if (mem.indexOfScalar(u8, ".()+|^$\\{}", ch) != null) try buf.append(a, '\\');
                try buf.append(a, ch);
            },
        }
    }
    try buf.append(a, '$');
    return @import("config_regex.zig").Regex.compile(a, buf.items);
}

pub const Tip = struct { name: Str, id: Oid, negative: bool, left: bool = false };
pub const Set = struct {
    store: *refs.Store,
    err: ?*std.Io.Writer,
    excludes: std.ArrayList(@import("config_regex.zig").Regex) = .empty,
    negate: bool = false,
    tips: std.ArrayList(Tip) = .empty,

    fn add(s: *Set, name: Str, id: Oid, negative: bool, left: bool) !void {
        try s.tips.append(s.store.repo.gpa, .{ .name = name, .id = id, .negative = negative != s.negate, .left = left });
    }
    pub fn selector(v: Str) bool {
        const key = v[0 .. mem.indexOfScalar(u8, v, '=') orelse v.len];
        return eq(v, "--all") or starts(v, "--glob=") or eq(key, "--branches") or eq(key, "--tags") or eq(key, "--remotes");
    }
    pub fn special(v: Str) bool {
        return starts(v, "--exclude-hidden=") or starts(v, "--exclude=") or selector(v) or eq(v, "--not") or eq(v, "--symbolic") or starts(v, "^") or (!starts(v, ":") and (mem.indexOf(u8, v, "..") != null or mem.endsWith(u8, v, "^@") or mem.endsWith(u8, v, "^!") or mem.indexOf(u8, v, "^-") != null));
    }
    fn select(s: *Set, v: Str) !void {
        const prefix: Str = if (starts(v, "--branches")) "refs/heads/" else if (starts(v, "--tags")) "refs/tags/" else if (starts(v, "--remotes")) "refs/remotes/" else "";
        var pat: Str = if (mem.indexOfScalar(u8, v, '=')) |i| v[i + 1 ..] else "*";
        if (starts(v, "--glob=") and !starts(pat, "refs/")) pat = s.store.fmt("refs/{s}", .{pat});
        if (mem.indexOfAny(u8, pat, "*?[") == null) pat = s.store.fmt("{s}/*", .{mem.trimEnd(u8, pat, "/")});
        const re = try glob(s.store.repo.gpa, pat);
        defer s.excludes.clearRetainingCapacity();
        outer: for (try s.store.list()) |ref| {
            if (!starts(ref.name, prefix)) continue;
            for (s.excludes.items) |exclude| if (exclude.matches(ref.name[prefix.len..])) continue :outer;
            if (re.matches(ref.name[prefix.len..])) try s.add(ref.name, ref.value.oid orelse continue, false, false);
        }
    }
    pub fn parse(s: *Set, v: Str) !void {
        const r = s.store.repo;
        if (eq(v, "--not")) {
            s.negate = !s.negate;
            return;
        }
        if (starts(v, "--exclude=")) return s.excludes.append(r.gpa, try glob(r.gpa, v[10..]));
        if (selector(v)) return s.select(v);
        if (!starts(v, ":")) {
            if (mem.indexOf(u8, v, "..")) |i| {
                const sym = starts(v[i..], "...");
                const j = i + @as(usize, if (sym) 3 else 2);
                const a = if (i == 0) "HEAD" else v[0..i];
                const b = if (j == v.len) "HEAD" else v[j..];
                const l = try refs.resolve(r, a, s.err);
                const h = try refs.resolve(r, b, s.err);
                try s.add(b, h, false, false);
                try s.add(a, l, !sym, sym);
                if (sym) for (try @import("merge_base.zig").bases(r, &.{ try refs.peel(r, l, .commit), try refs.peel(r, h, .commit) }, .normal)) |base| {
                    var buf: [64]u8 = undefined;
                    try s.add(try r.gpa.dupe(u8, base.hex(&buf)), base, true, false);
                };
                return;
            }
            if (mem.lastIndexOfScalar(u8, v, '^')) |i| {
                const op = v[i + 1 ..];
                if (eq(op, "@") or eq(op, "!") or starts(op, "-")) {
                    const name = v[0..i];
                    const id = try refs.peel(r, try refs.resolve(r, name, s.err), .commit);
                    const ps = (try log.Record.read(r, id)).parents;
                    const n = if (starts(op, "-")) (if (op.len == 1) @as(usize, 1) else try std.fmt.parseInt(usize, op[1..], 10)) else 0;
                    if (n > ps.len or (n == 0 and starts(op, "-"))) return error.BadParent;
                    if (!eq(op, "@")) try s.add(name, id, false, false);
                    for (ps, 1..) |p, k| if (n == 0 or n == k) try s.add(s.store.fmt("{s}^{d}", .{ name, k }), p, !eq(op, "@"), false);
                    return;
                }
            }
        }
        const neg = starts(v, "^");
        const name = if (neg) v[1..] else v;
        try s.add(name, try refs.resolve(r, name, s.err), neg, false);
    }
};

pub fn search(r: *const Repo, pattern: Str) !Oid {
    var store = refs.Store{ .repo = r };
    var w = log.Walker{ .repo = r };
    const re = try @import("config_regex.zig").Regex.compile(r.gpa, pattern);
    for (try store.list()) |ref| try w.include(refs.peel(r, ref.value.oid orelse continue, .commit) catch continue);
    if ((try store.follow("HEAD")).value.oid) |id| try w.include(id);
    for (try w.walk(.{})) |rec| if (re.matches(rec.message)) return rec.oid;
    return error.NotFound;
}
