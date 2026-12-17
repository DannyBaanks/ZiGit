//! Commit and tag headers: validation (as `hash-object` runs fsck) and commit building.
const std = @import("std");
const object = @import("object.zig");
const Allocator = std.mem.Allocator;

pub const FormatError = error{MalformedObject};

fn takeLine(rest: *[]const u8) ?[]const u8 {
    const nl = std.mem.indexOfScalar(u8, rest.*, '\n') orelse return null;
    const line = rest.*[0..nl];
    rest.* = rest.*[nl + 1 ..];
    return line;
}

fn expectOidLine(algo: object.Algo, rest: *[]const u8, key: []const u8) FormatError!void {
    const line = takeLine(rest) orelse return error.MalformedObject;
    if (!std.mem.startsWith(u8, line, key) or line.len <= key.len or line[key.len] != ' ') return error.MalformedObject;
    _ = object.Oid.parseHex(algo, line[key.len + 1 ..]) catch return error.MalformedObject;
}

/// "Name <email> <seconds> <+hhmm>"
pub fn validateIdent(ident: []const u8) FormatError!void {
    const lt = std.mem.indexOfScalar(u8, ident, '<') orelse return error.MalformedObject;
    if (lt < 2 or ident[lt - 1] != ' ') return error.MalformedObject;
    if (std.mem.indexOfScalar(u8, ident[0..lt], '>') != null) return error.MalformedObject;
    const gt = std.mem.indexOfScalarPos(u8, ident, lt, '>') orelse return error.MalformedObject;
    if (std.mem.indexOfScalar(u8, ident[lt + 1 .. gt], '<') != null) return error.MalformedObject;
    const tail = ident[gt + 1 ..];
    if (tail.len < 1 or tail[0] != ' ') return error.MalformedObject;
    const sp = std.mem.indexOfScalarPos(u8, tail, 1, ' ') orelse return error.MalformedObject;
    const secs = tail[1..sp];
    if (secs.len == 0 or (secs.len > 1 and secs[0] == '0')) return error.MalformedObject;
    for (secs) |c| if (!std.ascii.isDigit(c)) return error.MalformedObject;
    const tz = tail[sp + 1 ..];
    if (tz.len != 5 or (tz[0] != '+' and tz[0] != '-')) return error.MalformedObject;
    for (tz[1..]) |c| if (!std.ascii.isDigit(c)) return error.MalformedObject;
}

fn expectIdentLine(rest: *[]const u8, key: []const u8) FormatError!void {
    const line = takeLine(rest) orelse return error.MalformedObject;
    if (!std.mem.startsWith(u8, line, key) or line.len <= key.len or line[key.len] != ' ') return error.MalformedObject;
    try validateIdent(line[key.len + 1 ..]);
}

pub fn validateCommit(algo: object.Algo, data: []const u8) FormatError!void {
    var rest = data;
    try expectOidLine(algo, &rest, "tree");
    while (std.mem.startsWith(u8, rest, "parent ")) try expectOidLine(algo, &rest, "parent");
    try expectIdentLine(&rest, "author");
    try expectIdentLine(&rest, "committer");
}

pub fn validateTag(algo: object.Algo, data: []const u8) FormatError!void {
    var rest = data;
    try expectOidLine(algo, &rest, "object");
    const type_line = takeLine(&rest) orelse return error.MalformedObject;
    if (!std.mem.startsWith(u8, type_line, "type ")) return error.MalformedObject;
    _ = object.Kind.parse(type_line[5..]) orelse return error.MalformedObject;
    const tag_line = takeLine(&rest) orelse return error.MalformedObject;
    if (!std.mem.startsWith(u8, tag_line, "tag ") or tag_line.len == 4) return error.MalformedObject;
    if (std.mem.startsWith(u8, rest, "tagger ")) try expectIdentLine(&rest, "tagger");
}

/// git drops these from both ends of identity names and emails.
fn isCrud(c: u8) bool {
    return c <= 32 or c == ',' or c == ':' or c == ';' or c == '<' or c == '>' or c == '"' or c == '\\' or c == '\'';
}

pub fn trimCrud(s: []const u8) []const u8 {
    var a: usize = 0;
    var b: usize = s.len;
    while (a < b and isCrud(s[a])) a += 1;
    while (b > a and isCrud(s[b - 1])) b -= 1;
    return s[a..b];
}

pub const Ident = struct {
    name: []const u8,
    email: []const u8,
    /// Already in git's raw form: "<seconds> <+hhmm>".
    date: []const u8,
};

pub const DateError = error{BadDate};

/// Accepts git's raw forms "<seconds> <+hhmm>" and "@<seconds> <+hhmm>".
/// Writes the canonical form into `buf`.
pub fn parseRawDate(text: []const u8, buf: []u8) DateError![]const u8 {
    const t = std.mem.trim(u8, text, " ");
    const s = if (t.len > 0 and t[0] == '@') t[1..] else t;
    const sp = std.mem.indexOfScalar(u8, s, ' ') orelse return error.BadDate;
    const secs = std.fmt.parseInt(u64, s[0..sp], 10) catch return error.BadDate;
    const tz = std.mem.trim(u8, s[sp + 1 ..], " ");
    if (tz.len != 5 or (tz[0] != '+' and tz[0] != '-')) return error.BadDate;
    for (tz[1..]) |c| if (!std.ascii.isDigit(c)) return error.BadDate;
    return std.fmt.bufPrint(buf, "{d} {s}", .{ secs, tz }) catch error.BadDate;
}

pub fn build(
    gpa: Allocator,
    tree: object.Oid,
    parents: []const object.Oid,
    author: Ident,
    committer: Ident,
    message: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    var hex: [64]u8 = undefined;
    try w.print("tree {s}\n", .{tree.hex(&hex)});
    for (parents) |p| try w.print("parent {s}\n", .{p.hex(&hex)});
    try w.print("author {s} <{s}> {s}\n", .{ author.name, author.email, author.date });
    try w.print("committer {s} <{s}> {s}\n\n", .{ committer.name, committer.email, committer.date });
    try w.writeAll(message);
    return out.toOwnedSlice();
}

const testing = std.testing;

test "idents" {
    try validateIdent("A U Thor <author@example.com> 1112911993 -0700");
    try testing.expectError(error.MalformedObject, validateIdent("<a@b> 1 +0000"));
    try testing.expectError(error.MalformedObject, validateIdent("A <a@b> 01 +0000"));
    try testing.expectError(error.MalformedObject, validateIdent("A <a@b> 1 0000"));
    try testing.expectError(error.MalformedObject, validateIdent("A<a@b> 1 +0000"));
}

test "commit validation" {
    const ok = "tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904\n" ++
        "author A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nmsg\n";
    try validateCommit(.sha1, ok);
    try testing.expectError(error.MalformedObject, validateCommit(.sha1, "garbage\n"));
    try testing.expectError(error.MalformedObject, validateCommit(.sha256, ok));
}

test "raw dates and crud" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("1700000000 +0100", try parseRawDate("@1700000000 +0100", &buf));
    try testing.expectError(error.BadDate, parseRawDate("yesterday", &buf));
    try testing.expectEqualStrings("Ana", trimCrud(" <Ana>; "));
}
