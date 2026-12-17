//! Patch input borrows line slices (including their LF) from the original
//! message. Reverse the parsed representation once, before matching.
const std = @import("std");
const ci = @import("cmd_index.zig");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const Alloc = std.mem.Allocator;
pub fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
pub fn starts(x: Str, y: Str) bool {
    return std.mem.startsWith(u8, x, y);
}
pub fn chomp(x: Str) Str {
    return if (x.len > 0 and x[x.len - 1] == '\n') x[0 .. x.len - 1] else x;
}
pub fn split(a: Alloc, data: Str) ![]Str {
    var list: std.ArrayList(Str) = .empty;
    var rest = data;
    while (rest.len != 0) {
        const n = if (std.mem.indexOfScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
        try list.append(a, rest[0..n]);
        rest = rest[n..];
    }
    return list.items;
}
pub const Line = struct { kind: u8, data: Str, number: usize };
pub const Hunk = struct {
    old: usize,
    new: usize,
    lines: []Line,
    raw: []const Str,
    rejected: bool = false,
};
pub const Binary = struct {
    delta: bool,
    data: Str,
    pub fn decode(a: Alloc, lines: []const Str) !Binary {
        const alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~";
        const header = chomp(lines[0]);
        const delta = starts(header, "delta ");
        const size = try std.fmt.parseInt(u32, header[if (delta) @as(usize, 6) else 8..], 10);
        if (size > 256 * 1024 * 1024) return error.TooLarge;
        var packed_bytes: std.ArrayList(u8) = .empty;
        for (lines[1..]) |raw| {
            const line = chomp(raw);
            if (line.len == 0) break;
            var n: usize = switch (line[0]) {
                'A'...'Z' => line[0] - 'A' + 1,
                'a'...'z' => line[0] - 'a' + 27,
                else => return error.InvalidBinary,
            };
            if (line.len != 1 + ((n + 3) / 4) * 5) return error.InvalidBinary;
            var pos: usize = 1;
            while (n > 0) : (pos += 5) {
                var v: u64 = 0;
                for (line[pos..][0..5]) |digit| v = v * 85 + (std.mem.indexOfScalar(u8, alphabet, digit) orelse return error.InvalidBinary);
                if (v > std.math.maxInt(u32)) return error.InvalidBinary;
                var bytes: [4]u8 = undefined;
                std.mem.writeInt(u32, &bytes, @intCast(v), .big);
                try packed_bytes.appendSlice(a, bytes[0..@min(4, n)]);
                n -|= 4;
            }
        }
        var src: std.Io.Reader = .fixed(packed_bytes.items);
        const window = try a.alloc(u8, std.compress.flate.max_window_len);
        defer a.free(window);
        var z: @import("vendor/flate/Decompress.zig") = .init(&src, .zlib, window);
        const bytes = try z.reader.allocRemaining(a, .limited(size + 1));
        if (bytes.len != size or src.seek != packed_bytes.items.len) return error.InvalidBinary;
        return .{ .delta = delta, .data = bytes };
    }
};
pub const File = struct {
    source: Str,
    traditional: bool = false,
    old: Str = "",
    new: Str = "",
    old_mode: u32 = 0,
    new_mode: u32 = 0,
    create: bool = false,
    delete: bool = false,
    rename: bool = false,
    copy: bool = false,
    score: Str = "",
    rewrite: bool = false,
    before: Str = "",
    after: Str = "",
    binary: bool = false,
    blocks: [2]?Binary = .{ null, null },
    hunks: std.ArrayList(Hunk) = .empty,
    added: usize = 0,
    removed: usize = 0,
    pub fn path(f: File) Str {
        return if (f.delete) f.old else f.new;
    }
    fn reverse(f: *File) void {
        std.mem.swap(Str, &f.old, &f.new);
        std.mem.swap(u32, &f.old_mode, &f.new_mode);
        std.mem.swap(bool, &f.create, &f.delete);
        std.mem.swap(Str, &f.before, &f.after);
        std.mem.swap(?Binary, &f.blocks[0], &f.blocks[1]);
        std.mem.swap(usize, &f.added, &f.removed);
        for (f.hunks.items) |*h| {
            std.mem.swap(usize, &h.old, &h.new);
            for (h.lines) |*l| l.kind = switch (l.kind) {
                '+' => '-',
                '-' => '+',
                else => ' ',
            };
        }
    }
};
pub const Options = struct {
    strip: usize = 1,
    explicit: bool = false,
    prefix: Str = "",
    dir: Str = "",
    reverse: bool = false,
    recount: bool = false,
    empty: bool = false,
};
const Range = struct { start: u32, count: u32 };
fn parseRange(r: Str, prefix: u8) !Range {
    if (r.len < 2 or r[0] != prefix) return error.Malformed;
    var nums = std.mem.splitScalar(u8, r[1..], ',');
    const start = try std.fmt.parseInt(u32, nums.next().?, 10);
    const count = if (nums.next()) |n| try std.fmt.parseInt(u32, n, 10) else 1;
    if (nums.next() != null) return error.Malformed;
    return .{ .start = start, .count = count };
}
const Parser = struct {
    c: *Ctx,
    lines: []const Str,
    i: usize = 0,
    o: Options,
    fn fail(p: *Parser, comptime format: Str, args: anytype) error{InvalidPatch} {
        p.c.err.print("error: " ++ format ++ "\n", args) catch {};
        return error.InvalidPatch;
    }
    fn corrupt(p: *Parser) error{InvalidPatch} {
        return p.fail("corrupt patch at line {d}", .{p.i + 1});
    }
    fn line(p: *Parser) Str {
        return if (p.i < p.lines.len) chomp(p.lines[p.i]) else "";
    }
    fn pair(p: *Parser) bool {
        return starts(p.line(), "--- ") and p.i + 1 < p.lines.len and starts(p.lines[p.i + 1], "+++ ");
    }
    fn name(p: *Parser, raw: Str, extended: bool) !Str {
        var path = try ci.unquote(p.c.gpa, raw);
        const count = if (extended) p.o.strip -| 1 else p.o.strip;
        for (0..count) |_| {
            const slash = std.mem.indexOfScalar(u8, path, '/') orelse return "";
            path = path[slash + 1 ..];
        }
        if (path.len == 0 or p.o.dir.len == 0) return path;
        return std.mem.concat(p.c.gpa, u8, &.{ std.mem.trimEnd(u8, p.o.dir, "/"), "/", path });
    }
    fn header(p: *Parser, f: *File, raw: Str) !void {
        // Look for identical suffixes first. Unquoted names may contain spaces.
        var fallback: ?usize = null;
        for (raw, 0..) |ch, i| {
            if (ch != ' ' or i == 0 or i + 1 == raw.len) continue;
            if (raw[0] == '"' and raw[i - 1] != '"') continue;
            if (fallback == null) fallback = i;
            const left = p.name(raw[0..i], false) catch continue;
            const right = p.name(raw[i + 1 ..], false) catch continue;
            if (left.len > 0 and eq(left, right)) {
                f.old = left;
                f.new = right;
                return;
            }
        }
        if (fallback) |i| {
            f.old = p.name(raw[0..i], false) catch "";
            f.new = p.name(raw[i + 1 ..], false) catch "";
        }
    }
    fn hunk(p: *Parser, f: *File) !void {
        const start = p.i;
        var tokens = std.mem.tokenizeScalar(u8, p.line(), ' ');
        _ = tokens.next();
        const old = parseRange(tokens.next() orelse "", '-') catch return p.corrupt();
        const new = parseRange(tokens.next() orelse "", '+') catch return p.corrupt();
        if (!eq(tokens.next() orelse "", "@@")) return p.corrupt();
        p.i += 1;
        var a: usize = 0;
        var b: usize = 0;
        var lines: std.ArrayList(Line) = .empty;
        var changed = false;
        while (p.i < p.lines.len) {
            const raw = p.lines[p.i];
            if (starts(raw, "\\ ") and lines.items.len != 0) {
                const prev = &lines.items[lines.items.len - 1];
                prev.data = chomp(prev.data);
                p.i += 1;
                continue;
            }
            if (!p.o.recount and a == old.count and b == new.count) break;
            if (p.o.recount and (p.pair() or eq(raw, "-- \n"))) break;
            const kind = if (raw[0] == '\n') ' ' else raw[0];
            switch (kind) {
                ' ' => {
                    a += 1;
                    b += 1;
                },
                '+' => {
                    b += 1;
                    f.added += 1;
                    changed = true;
                },
                '-' => {
                    a += 1;
                    f.removed += 1;
                    changed = true;
                },
                else => break,
            }
            if (raw[raw.len - 1] != '\n') return p.corrupt();
            try lines.append(p.c.gpa, .{ .kind = kind, .data = if (raw[0] == '\n') raw else raw[1..], .number = p.i + 1 });
            p.i += 1;
        }
        if (lines.items.len == 0 or (!p.o.recount and (!changed or a != old.count or b != new.count))) return p.corrupt();
        try f.hunks.append(p.c.gpa, .{ .old = old.start, .new = new.start, .lines = lines.items, .raw = p.lines[start..p.i] });
    }
    fn file(p: *Parser, source: Str) !File {
        var f: File = .{ .source = source };
        const git = starts(p.line(), "diff --git ");
        const start = p.i;
        var extended = false;
        if (git) {
            try p.header(&f, p.line()[11..]);
            p.i += 1;
            while (p.i < p.lines.len) : (p.i += 1) {
                const l = p.line();
                if (starts(l, "index ")) {
                    var fields = std.mem.tokenizeScalar(u8, l[6..], ' ');
                    const ids = fields.next() orelse return p.corrupt();
                    const dots = std.mem.indexOf(u8, ids, "..") orelse return p.corrupt();
                    f.before = ids[0..dots];
                    f.after = ids[dots + 2 ..];
                    if (fields.next()) |m| {
                        f.old_mode = try mode(m);
                        f.new_mode = f.old_mode;
                    }
                    continue;
                } else if (starts(l, "new file mode ")) {
                    f.create = true;
                    f.new_mode = try mode(l[14..]);
                } else if (starts(l, "deleted file mode ")) {
                    f.delete = true;
                    f.old_mode = try mode(l[18..]);
                } else if (starts(l, "old mode ")) f.old_mode = try mode(l[9..]) else if (starts(l, "new mode ")) f.new_mode = try mode(l[9..]) else if (starts(l, "rename from ") or starts(l, "rename old ")) {
                    f.rename = true;
                    f.old = try p.name(l[if (l[7] == 'f') @as(usize, 12) else 11..], true);
                } else if (starts(l, "rename to ") or starts(l, "rename new ")) f.new = try p.name(l[if (l[7] == 't') @as(usize, 10) else 11..], true) else if (starts(l, "copy from ")) {
                    f.copy = true;
                    f.old = try p.name(l[10..], true);
                } else if (starts(l, "copy to ")) f.new = try p.name(l[8..], true) else if (starts(l, "similarity index ")) f.score = l[17..] else if (starts(l, "dissimilarity index ")) {
                    f.rewrite = true;
                    f.score = l[20..];
                } else break;
                extended = true;
            }
        }
        const saved = p.o;
        defer p.o = saved;
        if ((f.create and f.delete) or ((f.create or f.delete) and (f.rename or f.copy)) or (f.copy and f.rename)) return p.fail("inconsistent header lines {d} and {d}", .{ start + 2, p.i });
        if (!p.pair() and (starts(p.line(), "--- ") or starts(p.line(), "+++ "))) return p.fail("git diff header lacks filename information (line {d})", .{p.i + 1});
        if (p.pair()) {
            const left_raw = p.line()[4..];
            const left = label(left_raw, git);
            p.i += 1;
            const right_raw = p.line()[4..];
            const right = label(right_raw, git);
            p.i += 1;
            if (!git) {
                f.traditional = true;
                if (!p.o.explicit and (std.mem.indexOfScalar(u8, right, '/') == null or (p.o.prefix.len != 0 and starts(right, p.o.prefix)))) p.o.strip = 0;
                if (epoch(left_raw[left.len..])) f.create = true;
                if (epoch(right_raw[right.len..])) f.delete = true;
            }
            f.create = f.create or eq(left, "/dev/null");
            f.delete = f.delete or eq(right, "/dev/null");
            if (f.create and f.delete) return p.corrupt();
            if (!f.create) {
                const old = try p.name(left, false);
                if (git and (f.delete or f.rename or f.copy) and !eq(old, f.old)) return p.fail("git apply: bad git-diff - inconsistent old filename on line {d}", .{start + 2});
                if (old.len != 0) f.old = old;
            }
            if (!f.delete) {
                const new = try p.name(right, false);
                if (git and (f.create or f.rename or f.copy) and !eq(new, f.new)) return p.fail("git apply: bad git-diff - inconsistent new filename on line {d}", .{start + 2});
                if (new.len != 0) f.new = new;
            }
            if (!git) {
                var path = if (f.create or (!f.delete and starts(f.old, f.new))) f.new else f.old;
                if (path.len != 0 and !starts(path, p.o.prefix)) path = try std.mem.concat(p.c.gpa, u8, &.{ p.o.prefix, path });
                f.new = path;
                f.old = path;
            }
            if (f.create) f.old = f.new;
            if (f.delete) f.new = f.old;
        }
        if (f.old.len == 0 or f.new.len == 0) {
            if (git) return p.fail("git diff header lacks filename information when removing {d} leading pathname components (line {d})", .{ p.o.strip, p.i + 1 });
            return p.fail("unable to find filename in patch at line {d}", .{start + 1});
        }
        while (starts(p.line(), "@@ -")) try p.hunk(&f);
        if (eq(p.line(), "GIT binary patch")) {
            f.binary = true;
            p.i += 1;
            for (&f.blocks) |*block| {
                if (!starts(p.line(), "literal ") and !starts(p.line(), "delta ")) break;
                const at = p.i;
                while (p.i < p.lines.len and p.line().len != 0) p.i += 1;
                block.* = Binary.decode(p.c.gpa, p.lines[at..p.i]) catch return p.fail("corrupt binary patch at line {d}", .{at + 1});
                if (p.i < p.lines.len) p.i += 1;
            }
            if (f.blocks[0] == null) return p.corrupt();
        } else if (starts(p.line(), "Binary files ") or starts(p.line(), "Files ")) {
            f.binary = true;
            p.i += 1;
        }
        if (f.hunks.items.len == 0 and !extended and !f.binary) return p.fail("patch with only garbage at line {d}", .{p.i + 1});
        if (p.o.reverse) f.reverse();
        return f;
    }
};
fn mode(s: Str) !u32 {
    const m = try std.fmt.parseInt(u32, s, 8);
    return switch (m & 0o170000) {
        0o100000 => if (m & 0o100 != 0) @as(u32, 0o100755) else 0o100644,
        0o120000 => 0o120000,
        else => error.InvalidMode,
    };
}
fn label(raw: Str, git: bool) Str {
    if (!git) for (raw, 0..) |c, i| {
        if (c == '-' and i >= 5 and (raw[i - 5] == ' ' or raw[i - 5] == '\t') and i + 3 < raw.len and raw[i + 3] == '-')
            return std.mem.trimEnd(u8, raw[0 .. i - 4], " \t");
    };
    return raw[0 .. std.mem.indexOfScalar(u8, raw, '\t') orelse raw.len];
}
fn epoch(raw: Str) bool {
    const t = std.mem.trimStart(u8, raw, " \t");
    if (t.len < 25 or !(starts(t, "1970-01-01 ") or starts(t, "1969-12-31 "))) return false;
    const zone = std.mem.lastIndexOfScalar(u8, t, ' ') orelse return false;
    const z = t[zone + 1 ..];
    if (z.len < 5 or (z[0] != '+' and z[0] != '-')) return false;
    const offset = (std.fmt.parseInt(i32, z[1..3], 10) catch return false) * 60 + (std.fmt.parseInt(i32, z[z.len - 2 ..], 10) catch return false);
    const time = (std.fmt.parseInt(i32, t[11..13], 10) catch return false) * 60 + (std.fmt.parseInt(i32, t[14..16], 10) catch return false);
    return eq(t[16..19], ":00") and (if (z[0] == '-') 1440 - offset else offset) == time;
}
pub fn parse(c: *Ctx, source: Str, data: Str, o: Options) ![]File {
    var p: Parser = .{ .c = c, .lines = try split(c.gpa, data), .o = o };
    var files: std.ArrayList(File) = .empty;
    while (p.i < p.lines.len) {
        if (starts(p.line(), "diff --git ") or (p.pair() and p.i + 2 < p.lines.len and starts(p.lines[p.i + 2], "@@ -"))) {
            const f = p.file(source) catch |e| switch (e) {
                error.InvalidPatch => return e,
                error.InvalidMode, error.InvalidCharacter => return p.fail("invalid mode on line {d}: {s}", .{ p.i + 1, p.line() }),
                else => return p.corrupt(),
            };
            try files.append(c.gpa, f);
        } else if (starts(p.line(), "@@ -")) return p.fail("patch fragment without header at line {d}: {s}", .{ p.i + 1, p.line() }) else p.i += 1;
    }
    if (files.items.len == 0 and !o.empty) return p.fail("No valid patches in input (allow with \"--allow-empty\")", .{});
    if (o.reverse) std.mem.reverse(File, files.items);
    return files.items;
}
