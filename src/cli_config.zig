const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const mem = std.mem;
const path = std.fs.path;

pub fn quote(a: mem.Allocator, value: Str) !Str {
    var buf: std.ArrayList(u8) = .empty;
    try buf.append(a, '\'');
    for (value) |ch| {
        if (ch == '\'' or ch == '!') try buf.appendSlice(a, &.{ '\'', '\\', ch, '\'' }) else try buf.append(a, ch);
    }
    try buf.append(a, '\'');
    return buf.items;
}

pub fn unquote(a: mem.Allocator, rest: *Str) !Str {
    var buf: std.ArrayList(u8) = .empty;
    while (rest.len > 0 and rest.*[0] == '\'') {
        const end = mem.indexOfScalarPos(u8, rest.*, 1, '\'') orelse return error.BadParameter;
        try buf.appendSlice(a, rest.*[1..end]);
        rest.* = rest.*[end + 1 ..];
        if (rest.len < 2 or rest.*[0] != '\\' or (rest.*[1] != '\'' and rest.*[1] != '!')) return buf.items;
        try buf.append(a, rest.*[1]);
        rest.* = rest.*[2..];
    }
    return error.BadParameter;
}

pub const Param = struct { key: Str, value: ?Str };
pub fn next(a: mem.Allocator, rest: *Str) !Param {
    const key = try unquote(a, rest);
    var p: Param = .{ .key = key, .value = null };
    if (rest.len > 0 and rest.*[0] == '=') {
        rest.* = rest.*[1..];
        if (rest.len > 0 and rest.*[0] == '\'') p.value = try unquote(a, rest);
    } else if (mem.indexOfScalar(u8, key, '=')) |i| {
        p.key = key[0..i];
        p.value = key[i + 1 ..];
    }
    if (rest.len > 0 and !std.ascii.isWhitespace(rest.*[0])) return error.BadParameter;
    rest.* = mem.trimStart(u8, rest.*, &std.ascii.whitespace);
    return p;
}

pub const url_prefix = "hasconfig:remote.*.url:";
const starts = @import("transport.zig").starts;
pub fn condition(c: *Ctx, local: ?Str, file: Str, cond: Str, urls: ?@import("config.zig").Config) !bool {
    const a = c.gpa;
    var g: @import("ignore.zig").Glob = .{ .allocator = a };
    if (starts(cond, url_prefix)) {
        for ((urls orelse return false).entries.items) |e| {
            if (starts(e.section, "remote.") and mem.eql(u8, e.key, "url") and try g.glob(cond[url_prefix.len..], e.value)) return true;
        }
        return false;
    }
    const base = path.dirname(local orelse return false) orelse ".";
    const cwd = std.Io.Dir.cwd();
    const dir = try path.resolve(a, &.{ try std.process.currentPathAlloc(c.io, a), base });
    const colon = mem.indexOfScalar(u8, cond, ':') orelse return false;
    const kind = cond[0..colon];
    var pat: Str = cond[colon + 1 ..];
    if (mem.endsWith(u8, pat, "/")) pat = try mem.concat(a, u8, &.{ pat, "**" });
    if (std.ascii.eqlIgnoreCase(kind, "onbranch")) {
        const data = cwd.readFileAlloc(c.io, try path.join(a, &.{ dir, "HEAD" }), a, .limited(4096)) catch return false;
        const prefix = "ref: refs/heads/";
        return starts(data, prefix) and try g.glob(pat, mem.trimEnd(u8, data[prefix.len..], "\r\n"));
    }
    g.fold = std.ascii.eqlIgnoreCase(kind, "gitdir/i");
    if (!g.fold and !std.ascii.eqlIgnoreCase(kind, "gitdir")) return false;
    if (starts(pat, "~/")) {
        pat = try path.join(a, &.{ c.env.get("HOME") orelse return false, pat[2..] });
    } else if (starts(pat, "./")) {
        const root = try cwd.realPathFileAlloc(c.io, path.dirname(file) orelse ".", a);
        pat = try path.join(a, &.{ root, pat[2..] });
    } else if (!path.isAbsolute(pat)) pat = try mem.concat(a, u8, &.{ "**/", pat });
    if (try g.glob(pat, dir)) return true;
    if (c.env.get("PWD")) |pwd| {
        const here = try std.process.currentPathAlloc(c.io, a);
        if (mem.eql(u8, cwd.realPathFileAlloc(c.io, pwd, a) catch return false, here) and starts(dir, here)) return g.glob(pat, try mem.concat(a, u8, &.{ pwd, dir[here.len..] }));
    }
    return g.glob(pat, cwd.realPathFileAlloc(c.io, dir, a) catch return false);
}
