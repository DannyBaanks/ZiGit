//! Tree payload: repeated "<octal mode> <name>\0<raw oid>".
const std = @import("std");
const object = @import("object.zig");
const Allocator = std.mem.Allocator;
const Oid = object.Oid;

pub const Entry = struct {
    mode: u32,
    name: []const u8,
    oid: Oid,

    pub fn isTree(e: Entry) bool {
        return e.mode == 0o40000;
    }

    pub fn kindName(e: Entry) []const u8 {
        return switch (e.mode & 0o170000) {
            0o040000 => "tree",
            0o160000 => "commit",
            else => "blob",
        };
    }
};

pub const ParseError = error{ MalformedTree, ShortTree, BadMode, EmptyName, DuplicateEntries };

pub const Iterator = struct {
    algo: object.Algo,
    rest: []const u8,

    pub fn next(it: *Iterator) ParseError!?Entry {
        if (it.rest.len == 0) return null;
        if (it.rest.len < it.algo.len() + 3) return error.ShortTree;
        const sp = std.mem.indexOfScalar(u8, it.rest, ' ') orelse return error.ShortTree;
        const mode_text = it.rest[0..sp];
        const mode = std.fmt.parseInt(u32, mode_text, 8) catch return error.BadMode;
        const nul = std.mem.indexOfScalarPos(u8, it.rest, sp + 1, 0) orelse return error.ShortTree;
        const name = it.rest[sp + 1 .. nul];
        const end = nul + 1 + it.algo.len();
        if (end > it.rest.len) return error.ShortTree;
        if (name.len == 0) return error.EmptyName;
        const oid = Oid.fromBytes(it.algo, it.rest[nul + 1 .. end]);
        it.rest = it.rest[end..];
        return .{ .mode = mode, .name = name, .oid = oid };
    }
};

pub fn iterate(algo: object.Algo, data: []const u8) Iterator {
    return .{ .algo = algo, .rest = data };
}

/// git's tree order: a tree entry sorts as if its name ended in '/'.
pub fn entryOrder(a_name: []const u8, a_tree: bool, b_name: []const u8, b_tree: bool) std.math.Order {
    const n = @min(a_name.len, b_name.len);
    switch (std.mem.order(u8, a_name[0..n], b_name[0..n])) {
        .eq => {},
        else => |o| return o,
    }
    const ca: u8 = if (a_name.len > n) a_name[n] else if (a_tree) '/' else 0;
    const cb: u8 = if (b_name.len > n) b_name[n] else if (b_tree) '/' else 0;
    return std.math.order(ca, cb);
}

fn validMode(mode: u32) bool {
    return switch (mode) {
        0o100644, 0o100755, 0o120000, 0o40000, 0o160000 => true,
        else => false,
    };
}

/// Strict checks in the spirit of `git hash-object`'s fsck pass: canonical
/// modes, safe names, strictly increasing order.
pub fn validate(algo: object.Algo, data: []const u8) ParseError!void {
    if (try issue(algo, data)) |id| return if (id == .duplicateEntries) error.DuplicateEntries else error.MalformedTree;
}

pub const Issue = enum { zeroPaddedFilemode, badFilemode, hasDot, hasDotdot, hasDotgit, fullPathname, duplicateEntries, treeNotSorted };

pub fn issue(algo: object.Algo, data: []const u8) ParseError!?Issue {
    var it = iterate(algo, data);
    var prev: ?Entry = null;
    var rest_before = data;
    while (try it.next()) |e| {
        const mode_text = rest_before[0 .. std.mem.indexOfScalar(u8, rest_before, ' ') orelse unreachable];
        if (mode_text[0] == '0') return .zeroPaddedFilemode;
        if (!validMode(e.mode)) return .badFilemode;
        if (std.mem.eql(u8, e.name, ".")) return .hasDot;
        if (std.mem.eql(u8, e.name, "..")) return .hasDotdot;
        if (std.ascii.eqlIgnoreCase(e.name, ".git")) return .hasDotgit;
        if (std.mem.indexOfScalar(u8, e.name, '/') != null) return .fullPathname;
        if (prev) |p| {
            if (std.mem.eql(u8, p.name, e.name)) return .duplicateEntries;
            if (entryOrder(p.name, p.isTree(), e.name, e.isTree()) != .lt) return .treeNotSorted;
        }
        prev = e;
        rest_before = it.rest;
    }
    return null;
}

/// One line per entry, as `git cat-file -p` and `git ls-tree` print it.
pub fn print(w: *std.Io.Writer, algo: object.Algo, data: []const u8) !void {
    var it = iterate(algo, data);
    while (try it.next()) |e| {
        var hex: [64]u8 = undefined;
        try w.print("{o:0>6} {s} {s}\t{s}\n", .{ e.mode, e.kindName(), e.oid.hex(&hex), e.name });
    }
}

/// Sorts and serializes entries; modes are written without leading zeros.
pub fn build(gpa: Allocator, entries: []Entry) ![]u8 {
    std.mem.sort(Entry, entries, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return entryOrder(a.name, a.isTree(), b.name, b.isTree()) == .lt;
        }
    }.lt);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (entries) |e| {
        try out.writer.print("{o} {s}\x00", .{ e.mode, e.name });
        try out.writer.writeAll(e.oid.bytes());
    }
    return out.toOwnedSlice();
}

const testing = std.testing;

test "tree order puts 'a' file before 'a.b' and 'a' tree after it" {
    try testing.expectEqual(std.math.Order.lt, entryOrder("a", false, "a.b", false));
    try testing.expectEqual(std.math.Order.gt, entryOrder("a", true, "a.b", false));
    try testing.expectEqual(std.math.Order.lt, entryOrder("a.b", false, "a", true));
}

test "build, iterate and validate" {
    const gpa = testing.allocator;
    const blob = object.hash(.sha1, .blob, "x");
    var entries = [_]Entry{
        .{ .mode = 0o40000, .name = "a", .oid = object.hash(.sha1, .tree, "") },
        .{ .mode = 0o100644, .name = "a.b", .oid = blob },
        .{ .mode = 0o100755, .name = "run", .oid = blob },
    };
    const data = try build(gpa, &entries);
    defer gpa.free(data);
    try validate(.sha1, data);
    var it = iterate(.sha1, data);
    try testing.expectEqualStrings("a.b", (try it.next()).?.name);
    try testing.expectEqualStrings("a", (try it.next()).?.name);
    try testing.expectEqualStrings("run", (try it.next()).?.name);
    try testing.expect((try it.next()) == null);
}

test "validate rejects unsorted, dupes, bad modes and names" {
    const gpa = testing.allocator;
    const blob = object.hash(.sha1, .blob, "x");
    const cases = [_][2]Entry{
        .{ .{ .mode = 0o100644, .name = "b", .oid = blob }, .{ .mode = 0o100644, .name = "a", .oid = blob } },
        .{ .{ .mode = 0o100644, .name = "a", .oid = blob }, .{ .mode = 0o100644, .name = "a", .oid = blob } },
        .{ .{ .mode = 0o100664, .name = "a", .oid = blob }, .{ .mode = 0o100644, .name = "b", .oid = blob } },
        .{ .{ .mode = 0o100644, .name = ".git", .oid = blob }, .{ .mode = 0o100644, .name = "b", .oid = blob } },
    };
    for (cases) |pair| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (pair) |e| {
            try out.writer.print("{o} {s}\x00", .{ e.mode, e.name });
            try out.writer.writeAll(e.oid.bytes());
        }
        const expected = if (std.mem.eql(u8, pair[0].name, pair[1].name)) error.DuplicateEntries else error.MalformedTree;
        try testing.expectError(expected, validate(.sha1, out.written()));
    }
    try testing.expectError(error.ShortTree, validate(.sha1, "100644 a\x00short"));
}
