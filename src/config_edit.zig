//! Splice a single change into the original bytes. Never serialize the rest
//! of the file from decoded values (doing so loses whitespace and comments).
const std = @import("std");
const cfg = @import("config.zig");
const Str = []const u8;
const Writer = std.Io.Writer;

fn header(out: *Writer, section: Str) !void {
    const dot = std.mem.indexOfScalar(u8, section, '.') orelse section.len;
    if (dot == 0 or std.mem.indexOfScalar(u8, section, '\n') != null) return error.InvalidSection;
    for (section[0..dot]) |ch| if (!cfg.nameChar(ch)) return error.InvalidSection;
    try out.print("[{s}", .{section[0..dot]});
    if (dot != section.len) {
        try out.writeAll(" \"");
        for (section[dot + 1 ..]) |ch| {
            if (ch == '\\' or ch == '"') try out.writeByte('\\');
            try out.writeByte(ch);
        }
        try out.writeByte('"');
    }
    try out.writeAll("]\n");
}

pub fn assignment(out: *Writer, key: Str, v: Str) !void {
    try out.print("\t{s} = ", .{key});
    const quote = (v.len != 0 and (v[0] == ' ' or v[v.len - 1] == ' ')) or std.mem.indexOfAny(u8, v, ";#\r") != null;
    if (quote) try out.writeByte('"');
    for (v) |ch| switch (ch) {
        '\n' => try out.writeAll("\\n"),
        '\t' => try out.writeAll("\\t"),
        '"', '\\' => try out.writeAll(&.{ '\\', ch }),
        else => try out.writeByte(ch),
    };
    if (quote) try out.writeByte('"');
    try out.writeByte('\n');
}

fn endOfSection(ss: []const cfg.Section, idx: usize, total: usize) usize {
    return if (idx + 1 < ss.len) ss[idx + 1].start else total;
}

pub fn sectionEdit(out: *Writer, text: Str, conf: *const cfg.Config, old: Str, new: ?Str) !void {
    var cursor: usize = 0;
    var found = false;
    const ss = conf.sections.items;
    for (ss, 0..) |s, i| {
        if (!std.mem.eql(u8, s.spelling, old)) continue;
        found = true;
        try out.writeAll(text[cursor..s.start]);
        if (new) |name| {
            try header(out, name);
            cursor = s.close;
            while (cursor < text.len and (text[cursor] == ' ' or text[cursor] == '\t')) cursor += 1;
            if (cursor < text.len) {
                if (text[cursor] == '\n') cursor += 1 else try out.writeByte('\t');
            }
        } else cursor = endOfSection(ss, i, text.len);
    }
    if (!found) return error.NoSection;
    try out.writeAll(text[cursor..]);
}

pub const Edit = struct {
    key: Str,
    value: ?Str,
    append: bool,
    multiple: bool,
};

pub fn change(a: std.mem.Allocator, out: *Writer, text: Str, conf: *const cfg.Config, edit: Edit, filter: anytype) !void {
    const dot = std.mem.lastIndexOfScalar(u8, edit.key, '.').?;
    const sec = edit.key[0..dot];
    const key = edit.key[dot + 1 ..];
    const entries = conf.entries.items;
    const ss = conf.sections.items;
    const hit = try a.alloc(bool, entries.len);
    var last: ?usize = null;
    for (entries, 0..) |e, i| {
        const matches = if (e.implicit and (filter.re != null or filter.fixed != null)) filter.negate else filter.matches(e.raw());
        hit[i] = !edit.append and cfg.sameSection(e.section, sec) and std.ascii.eqlIgnoreCase(e.key, key) and matches;
        if (hit[i]) {
            if (last != null and !edit.multiple) return error.Multiple;
            last = i;
        }
    }
    if (last == null) {
        const value = edit.value orelse return error.Missing;
        var insert: ?usize = null;
        for (ss) |s| {
            if (cfg.sameSection(s.name, sec) or (std.ascii.eqlIgnoreCase(s.spelling, sec) and std.mem.indexOfScalar(u8, text[s.start..s.close], '"') == null)) insert = s.insert;
        }
        const offset = insert orelse text.len;
        try out.writeAll(text[0..offset]);
        if (offset > 0 and text[offset - 1] != '\n') try out.writeByte('\n');
        if (insert == null) try header(out, sec);
        try assignment(out, key, value);
        try out.writeAll(text[offset..]);
        return;
    }

    var cursor: usize = 0;
    var i: usize = 0;
    while (i < ss.len) {
        const s = ss[i];
        var end = i + 1;
        // Git treats adjacent instances of a section as one for pruning.
        while (end < ss.len and std.mem.eql(u8, ss[end].name, s.name)) end += 1;
        const stop = ss[end - 1].last;
        if (edit.value == null and stop > s.first and std.mem.indexOfScalar(bool, hit[s.first..stop], false) == null) {
            for (ss[i..end]) |part| {
                if (part.commented or part.preceded_by_comment) break;
            } else {
                try out.writeAll(text[cursor..s.start]);
                cursor = endOfSection(ss, end - 1, text.len);
                i = end;
                continue;
            }
        }
        for (s.first..stop) |j| {
            if (!hit[j]) continue;
            const e = entries[j];
            var start = e.start;
            while (start > cursor and (text[start - 1] == ' ' or text[start - 1] == '\t')) start -= 1;
            try out.writeAll(text[cursor..start]);
            if (start != 0 and text[start - 1] != '\n') try out.writeByte('\n');
            if (j == last.?) if (edit.value) |v| try assignment(out, key, v);
            cursor = e.end;
        }
        i = end;
    }
    try out.writeAll(text[cursor..]);
}
