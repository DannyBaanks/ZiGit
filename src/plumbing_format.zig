const std = @import("std");
const mem = std.mem;
const Session = @import("plumbing_refs.zig").Session;
const atoms = @import("plumbing_atoms.zig");
const p = @import("plumbing.zig");
const Token = p.Token;
const Str = []const u8;
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const Pad = @import("history_pretty.zig").Pad;
pub const Quote = enum { none, shell, perl, python, tcl };

fn quote(w: *std.Io.Writer, value: Str, mode: Quote) !void {
    if (mode == .none) return w.writeAll(value);
    if (mode == .shell) return @import("plumbing_rev.zig").shell(w, value, true);
    const mark: u8 = if (mode == .tcl) '"' else '\'';
    try w.writeByte(mark);
    for (value) |c| {
        if (c == '\n' and mode != .perl) {
            try w.writeAll("\\n");
            continue;
        }
        if (mode == .tcl) {
            if (c == '\t') {
                try w.writeAll("\\t");
                continue;
            }
            if (c == '\r') {
                try w.writeAll("\\r");
                continue;
            }
            if (mem.indexOfScalar(u8, "[]{}$", c) != null) try w.writeByte('\\');
        }
        if (c == mark or c == '\\') try w.writeByte('\\');
        try w.writeByte(c);
    }
    try w.writeByte(mark);
}

fn pad(q: *Session, arg: Str) Pad {
    var parts = mem.splitScalar(u8, arg, ',');
    var spec = Pad{ .width = 0, .alignment = .left };
    var width = false;
    while (parts.next()) |part| {
        const v = if (starts(part, "position=")) part[9..] else if (starts(part, "width=")) part[6..] else part;
        if (eq(v, "middle")) spec.alignment = .center else if (eq(v, "right")) spec.alignment = .right else if (eq(v, "left")) spec.alignment = .left else {
            spec.width = std.fmt.parseInt(u16, v, 10) catch q.ctx.die("unrecognized %(align) argument: {s}", .{part});
            width = true;
        }
    }
    if (!width) q.ctx.die("positive width expected with the %(align) atom", .{});
    return spec;
}

pub fn parse(q: *Session, fmt: Str) ![]Token {
    var f = p.Format{ .rest = fmt, .mode = .ref };
    var out: std.ArrayList(Token) = .empty;
    var reset = false;
    var stack: [64]enum { condition, yes, no, alignment } = undefined;
    var depth: usize = 0;
    while (f.next(q.ctx)) |token| {
        if (token == .atom) {
            const a = token.atom;
            if (eq(a, "if") or starts(a, "if:equals=") or starts(a, "if:notequals=") or starts(a, "align:")) {
                if (depth == stack.len) q.ctx.die("format nesting too deep", .{});
                const alignment = starts(a, "align:");
                if (alignment) _ = pad(q, a[6..]);
                stack[depth] = if (alignment) .alignment else .condition;
                depth += 1;
            } else if (eq(a, "then")) {
                if (depth == 0 or stack[depth - 1] != .condition) q.ctx.die("format: unexpected %(then)", .{});
                stack[depth - 1] = .yes;
            } else if (eq(a, "else")) {
                if (depth == 0 or stack[depth - 1] != .yes) q.ctx.die("format: unexpected %(else)", .{});
                stack[depth - 1] = .no;
            } else if (eq(a, "end")) {
                if (depth == 0 or stack[depth - 1] == .condition) q.ctx.die("format: unexpected %(end)", .{});
                depth -= 1;
            } else {
                try atoms.validate(q, a);
                if (starts(a, "color:")) reset = !eq(a, "color:reset");
            }
        }
        try out.append(q.ctx.gpa, token);
    }
    if (depth != 0) q.ctx.die("format: %(end) atom missing", .{});
    if (reset and q.color) try out.append(q.ctx.gpa, .{ .literal = "\x1b[m" });
    return out.items;
}

const Render = struct {
    item: *atoms.Item,
    rest: []const Token,
    separator: Str = "",

    // Only outermost substitutions are quoted. Recursive blocks therefore
    // evaluate conditions and widths against the unquoted bytes.
    fn block(r: *Render, outer: bool) anyerror!Str {
        const q = r.item.q;
        var text = std.Io.Writer.Allocating.init(q.ctx.gpa);
        const w = &text.writer;
        while (r.rest.len != 0) {
            const t = r.rest[0];
            r.rest = r.rest[1..];
            switch (t) {
                .literal => |s| try w.writeAll(s),
                .byte => |c| try w.writeByte(c),
                .atom => |a| {
                    if (eq(a, "then") or eq(a, "end") or eq(a, "else")) {
                        r.separator = a;
                        break;
                    }
                    const value = if (starts(a, "align:")) blk: {
                        var inner = std.Io.Writer.Allocating.init(q.ctx.gpa);
                        try inner.writer.writeAll(try r.block(false));
                        try pad(q, a[6..]).apply(&inner.writer, 0);
                        break :blk inner.written();
                    } else if (eq(a, "if") or starts(a, "if:")) blk: {
                        const condition = try r.block(false);
                        const ok = if (starts(a, "if:equals=")) eq(condition, a[10..]) else if (starts(a, "if:notequals=")) !eq(condition, a[13..]) else mem.trim(u8, condition, " \t\r\n").len > 0;
                        const yes = try r.block(false);
                        const no = if (eq(r.separator, "else")) try r.block(false) else "";
                        break :blk if (ok) yes else no;
                    } else try r.item.get(a, false);
                    try quote(w, value, if (outer) q.quote else .none);
                },
            }
        }
        return text.written();
    }
};

pub fn render(item: *atoms.Item, tokens: []const Token) !Str {
    var r = Render{ .item = item, .rest = tokens };
    return r.block(true);
}
