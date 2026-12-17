const std = @import("std");
const refs = @import("refs.zig");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const mem = std.mem;
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;

pub const Token = union(enum) { literal: Str, atom: Str, byte: u8 };

/// The three format dialects share %(...) but disagree on hex escapes.
pub const Format = struct {
    rest: Str,
    mode: enum { tree, batch, ref },

    pub fn next(f: *Format, ctx: *Ctx) ?Token {
        const text = f.rest;
        if (text.len == 0) return null;
        const n = mem.indexOfScalar(u8, text, '%') orelse text.len;
        if (n != 0) {
            f.rest = text[n..];
            return .{ .literal = text[0..n] };
        }
        f.rest = text[1..];
        if (starts(f.rest, "(")) {
            const end = mem.indexOfScalar(u8, text, ')') orelse switch (f.mode) {
                .tree => ctx.die("bad ls-tree format: element '{s}' does not end in ')'", .{f.rest}),
                .batch => ctx.die("format element '{s}' does not end in ')'", .{f.rest}),
                .ref => ctx.die("bad format: {s}", .{text}),
            };
            f.rest = text[end + 1 ..];
            return .{ .atom = text[2..end] };
        }
        if (starts(f.rest, "%")) {
            f.rest = text[2..];
            return .{ .byte = '%' };
        }
        const offset: usize = if (f.mode == .tree) 2 else 1;
        if (f.mode != .batch and (f.mode != .tree or starts(f.rest, "x")) and text.len >= offset + 2) {
            if (std.fmt.parseInt(u8, text[offset..][0..2], 16)) |b| {
                f.rest = text[offset + 2 ..];
                return .{ .byte = b };
            } else |_| {}
        }
        if (f.mode == .tree) ctx.die("bad ls-tree format: element '{s}' does not start with '('", .{f.rest});
        return .{ .byte = '%' };
    }
};

const State = @import("cmd_index.zig").State;
const Matcher = @import("ignore.zig").Matcher;

pub const Globs = struct {
    const Spec = struct {
        original: Str,
        path: Str,
        exclude: bool,
        regex: ?@import("config_regex.zig").Regex = null,
        glob: bool = false,
        fold: bool = false,

        fn matches(spec: Spec, m: *Matcher, path: Str) !bool {
            const prefix = if (spec.fold) std.ascii.startsWithIgnoreCase(path, spec.path) else starts(path, spec.path);
            if (spec.path.len == 0 or (prefix and (path.len == spec.path.len or path[spec.path.len] == '/'))) return true;
            if (spec.glob) {
                m.fold = spec.fold;
                return m.glob(spec.path, path);
            }
            if (spec.regex) |re| return re.matches(if (spec.fold) try std.ascii.allocLowerString(m.s.ctx.gpa, path) else path);
            return false;
        }
    };
    specs: std.ArrayList(Spec) = .empty,
    has_positive: bool = false,
    matcher: *Matcher = undefined,

    pub fn add(g: *Globs, s: *State, original: Str) !void {
        var text = original;
        var spec = Spec{ .original = original, .path = "", .exclude = false };
        var top = false;
        var literal = false;
        if (starts(text, ":(")) {
            const end = mem.indexOfScalar(u8, text, ')') orelse return s.fatal("Missing ')' at the end of pathspec magic in '{s}'", .{original});
            var parts = mem.splitScalar(u8, text[2..end], ',');
            while (parts.next()) |part| {
                if (eq(part, "top")) {
                    top = true;
                } else if (eq(part, "icase")) {
                    spec.fold = true;
                } else if (eq(part, "glob")) {
                    spec.glob = true;
                } else if (eq(part, "literal")) {
                    literal = true;
                } else if (eq(part, "exclude") or eq(part, "!")) {
                    spec.exclude = true;
                } else return s.fatal("Invalid pathspec magic '{s}' in '{s}'", .{ part, original });
            }
            text = text[end + 1 ..];
        } else if (starts(text, ":/") or starts(text, ":!") or starts(text, ":^")) {
            top = text[1] == '/';
            spec.exclude = !top;
            text = text[2..];
        }
        if (spec.glob and literal) return s.fatal("'literal' and 'glob' are incompatible", .{});
        var state = s.*;
        if (top) state.prefix = "";
        spec.path = mem.trimEnd(u8, try state.normalize(text), "/");
        // Ordinary git pathspec wildcards can span slashes. Explicit glob
        // magic instead uses the pathname-aware matcher shared with ignore.
        if (!literal and !spec.glob and mem.indexOfAny(u8, spec.path, "*?[") != null) {
            const pattern = if (spec.fold) try std.ascii.allocLowerString(s.ctx.gpa, spec.path) else spec.path;
            spec.regex = @import("history.zig").glob(s.ctx.gpa, pattern) catch |e| switch (e) {
                error.InvalidPattern => null,
                else => return e,
            };
        }
        try g.specs.append(s.ctx.gpa, spec);
        if (!spec.exclude) g.has_positive = true;
    }

    pub fn prepare(g: *Globs, s: *State, check: bool) !void {
        g.matcher = try s.ctx.gpa.create(Matcher);
        g.matcher.* = .{ .s = s, .common = &.{}, .fold = false };
        if (check) {
            for (g.specs.items) |spec| {
                if (spec.exclude) continue;
                for (s.idx.entries.items) |e| {
                    if (try spec.matches(g.matcher, e.path)) break;
                } else {
                    try s.ctx.err.print("error: pathspec '{s}' did not match any file(s) known to git\n", .{spec.original});
                    s.code = 1;
                }
            }
            if (s.code != 0) try s.ctx.err.writeAll("Did you forget to 'git add'?\n");
        }
        if (!g.has_positive and s.prefix.len != 0) try g.add(s, ".");
    }

    pub fn matches(g: Globs, path: Str) !bool {
        var found = !g.has_positive;
        for (g.specs.items) |spec| {
            if (found and !spec.exclude) continue;
            if (try spec.matches(g.matcher, path)) {
                if (spec.exclude) return false;
                found = true;
            }
        }
        return found;
    }
};

const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;

pub fn lessId(_: void, a: Oid, b: Oid) bool {
    return mem.lessThan(u8, a.bytes(), b.bytes());
}

pub fn inventory(ctx: *Ctx, r: *Repo) ![]Oid {
    var g = @import("maint.zig").Graph{ .r = r, .c = ctx };
    try g.inventory();
    // Sorting map keys in place would invalidate its hash index.
    const ids = try ctx.gpa.dupe(Oid, g.nodes.keys());
    mem.sort(Oid, ids, {}, lessId);
    return ids;
}

pub const Storage = struct { disk: u64, base: Oid };

/// On-disk size and delta base, from the pack index and the entry header
/// (the pack itself is never decoded). Loose objects report their file size.
pub fn storage(r: *const Repo, id: Oid) !Storage {
    const zero = Oid{ .algo = r.algo };
    if (r.commonDir().openDir(r.io, "objects/pack", .{ .iterate = true })) |dir_| {
        var dir = dir_;
        defer dir.close(r.io);
        var it = dir.iterate();
        while (try it.next(r.io)) |file| {
            if (!mem.endsWith(u8, file.name, ".idx")) continue;
            const idx = r.pack_cache.idx.load(dir, r.io, file.name, r.algo) catch continue;
            const at = idx.offsetOf(id) catch continue;
            var name_buf: [std.fs.max_name_bytes]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "{s}.pack", .{file.name[0 .. file.name.len - 4]});
            const f = try dir.openFile(r.io, name, .{});
            defer f.close(r.io);
            var end = (try f.stat(r.io)).size - r.algo.len();
            for (idx.rows) |row| if (row.offset > at and row.offset < end) {
                end = row.offset;
            };
            var buf: [128]u8 = undefined;
            var reader = f.reader(r.io, &buf);
            try reader.seekTo(at);
            const h = try @import("pack_stream.zig").header(&reader.interface, r.algo, at);
            var base = h.ref orelse zero;
            if (h.ofs) |pos| for (idx.rows) |row| if (row.offset == pos) {
                base = row.id;
                break;
            };
            return .{ .disk = end - at, .base = base };
        }
    } else |_| {}
    var buf: [64]u8 = undefined;
    const hex = id.hex(&buf);
    const path = try std.fmt.allocPrint(r.gpa, "objects/{s}/{s}", .{ hex[0..2], hex[2..] });
    return .{ .disk = (try r.commonDir().statFile(r.io, path, .{})).size, .base = zero };
}
