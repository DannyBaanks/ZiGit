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
            const end = mem.indexOfScalar(u8, text, ')') orelse ctx.die("bad format: {s}", .{text});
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

pub const Globs = struct {
    patterns: std.ArrayList(@import("config_regex.zig").Regex) = .empty,

    pub fn prepare(g: *Globs, s: *@import("cmd_index.zig").State, specs: []const Str, check: bool) !void {
        for (specs) |spec| {
            if (mem.indexOfAny(u8, spec, "*?[") != null) {
                if (@import("history.zig").glob(s.ctx.gpa, spec)) |re| {
                    try g.patterns.append(s.ctx.gpa, re);
                    if (check) {
                        for (s.idx.entries.items) |e| {
                            if (re.matches(e.path)) break;
                        } else try @import("worktree.zig").checkTracked(s, &.{spec});
                    }
                    continue;
                } else |e| if (e != error.InvalidPattern) return e;
            }
            if (check) try @import("worktree.zig").checkTracked(s, &.{spec});
        }
    }

    pub fn matches(g: Globs, path: Str) bool {
        for (g.patterns.items) |re| if (re.matches(path)) return true;
        return false;
    }
};
