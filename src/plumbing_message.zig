const std = @import("std");
const mem = std.mem;
const Session = @import("plumbing_refs.zig").Session;
const names = @import("history_names.zig");
const history = @import("history.zig");
const eq = history.eq;
const starts = history.starts;
const Str = []const u8;
const Writer = std.Io.Writer.Allocating;

pub fn describe(q: *Session, arg: Str, oid: ?@import("object.zig").Oid) !Str {
    const a = q.ctx.gpa;
    var opt = names.Opt{ .allow_empty = true };
    var parts = mem.tokenizeScalar(u8, arg, ',');
    while (parts.next()) |part| {
        if (eq(part, "tags")) {
            opt.tags = true;
        } else if (starts(part, "abbrev=")) {
            opt.width = std.fmt.parseInt(usize, part[7..], 10) catch q.ctx.die("invalid abbrev: {s}", .{part});
        } else if (starts(part, "match=")) {
            try opt.patterns.append(a, try history.glob(a, part[6..]));
        } else if (starts(part, "exclude=")) {
            try opt.exclude.append(a, try history.glob(a, part[8..]));
        } else {
            q.ctx.die("unrecognized %(describe) argument: {s}", .{arg[part.ptr - arg.ptr ..]});
        }
    }
    const id = @import("refs.zig").peel(q.s.repo, oid orelse return "", .commit) catch return "";
    var out = Writer.init(a);
    var sub = q.ctx.*;
    sub.out = &out.writer;
    try names.describe(&sub, &q.s, opt, try names.candidates(&q.s, opt, false), id);
    return mem.trimEnd(u8, out.written(), "\n");
}

fn decode(q: *Session, text: Str) !Str {
    var out = Writer.init(q.ctx.gpa);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (starts(text[i..], "%x") and i + 4 <= text.len) {
            if (std.fmt.parseInt(u8, text[i + 2 ..][0..2], 16)) |v| {
                try out.writer.writeByte(v);
                i += 3;
                continue;
            } else |_| {}
        }
        try out.writer.writeByte(text[i]);
    }
    return out.written();
}

fn trailerKey(line: Str) ?Str {
    const colon = mem.indexOfScalar(u8, line, ':') orelse return null;
    const key = mem.trimEnd(u8, line[0..colon], " \t");
    if (key.len == 0) return null;
    for (key) |c| if (c != '-' and !std.ascii.isAlphanumeric(c)) return null;
    return key;
}

pub fn trailers(q: *Session, options: Str, raw: Str) !Str {
    const a = q.ctx.gpa;
    var only = false;
    var unfold = false;
    var key_only = false;
    var value_only = false;
    var keys: std.ArrayList(Str) = .empty;
    var sep: ?Str = null;
    var join: Str = ": ";
    var parts = mem.tokenizeScalar(u8, options, ',');
    while (parts.next()) |part| {
        const option = mem.sliceTo(part, '=');
        const value = if (option.len < part.len) part[option.len + 1 ..] else "";
        const enabled = option.len == part.len or @import("refs.zig").boolean(value, false);
        if (eq(option, "only")) only = enabled else if (eq(option, "unfold")) unfold = enabled else if (eq(option, "keyonly")) key_only = enabled else if (eq(option, "valueonly")) value_only = enabled else if (eq(option, "key")) {
            if (option.len == part.len) q.ctx.die("expected %(trailers:key=<value>)", .{});
            try keys.append(a, mem.trimEnd(u8, value, ":"));
            only = true;
        } else if (eq(option, "separator")) sep = try decode(q, value) else if (eq(option, "key_value_separator")) join = try decode(q, value) else q.ctx.die("unknown %(trailers) argument: {s}", .{part});
    }
    const msg = mem.trimEnd(u8, raw, "\n");
    const at = mem.lastIndexOf(u8, msg, "\n\n") orelse return "";
    const tail = msg[at + 2 ..];
    var lines = mem.splitScalar(u8, tail, '\n');
    var total: usize = 0;
    var valid: usize = 0;
    var recognized = false;
    var out = Writer.init(a);
    while (lines.next()) |line| {
        total += 1;
        const key = trailerKey(line);
        var include = !only;
        var value = line;
        if (key) |k| {
            valid += 1;
            recognized = recognized or std.ascii.eqlIgnoreCase(k, "Signed-off-by");
            include = keys.items.len == 0;
            for (keys.items) |wanted| if (std.ascii.eqlIgnoreCase(k, wanted)) {
                include = true;
                break;
            };
            value = mem.trim(u8, line[mem.indexOfScalar(u8, line, ':').? + 1 ..], " \t");
            var folded = Writer.init(a);
            while (lines.index) |i| {
                if (i >= tail.len or (tail[i] != ' ' and tail[i] != '\t')) break;
                const next = lines.next().?;
                if (folded.writer.end == 0) try folded.writer.writeAll(value);
                try folded.writer.writeByte(if (unfold) ' ' else '\n');
                try folded.writer.writeAll(if (unfold) mem.trimStart(u8, next, " \t") else next);
                value = folded.written();
            }
        }
        if (!include) continue;
        if (sep != null and out.writer.end != 0) try out.writer.writeAll(sep.?);
        if (key) |k| {
            if (!value_only) try out.writer.writeAll(k);
            if (!value_only and !key_only) try out.writer.writeAll(join);
        }
        if (!key_only or key == null) try out.writer.writeAll(value);
        if (sep == null) try out.writer.writeByte('\n');
    }
    if (valid < total and (!recognized or valid * 4 < total)) return "";
    return out.written();
}
