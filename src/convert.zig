//! Clean and smudge regular files. Keep the worktree stat separate from
//! the bytes used for object identity, including during dirty checks.
const std = @import("std");
const mem = std.mem;
const ci = @import("cmd_index.zig");
const State = ci.State;
const attr = @import("attr.zig");
const Oid = @import("object.zig").Oid;
const Str = []const u8;
const filter = @import("convert_filter.zig");

pub const Action = enum { inspect, diff, write, renormalize };

const Stats = struct {
    lf: usize = 0,
    crlf: usize = 0,
    binary: bool = false,

    fn scan(data: Str) Stats {
        var result: Stats = .{};
        var printable: usize = 0;
        var controls: usize = 0;
        for (data, 0..) |c, i| switch (c) {
            0 => result.binary = true,
            '\r' => if (i + 1 == data.len or data[i + 1] != '\n') {
                result.binary = true;
            },
            '\n' => if (i > 0 and data[i - 1] == '\r') {
                result.crlf += 1;
            } else {
                result.lf += 1;
            },
            1...7, 11, 14...26, 28...31, 127 => controls += 1,
            else => printable += 1,
        };
        if (data.len != 0 and data[data.len - 1] == 26) controls -= 1;
        if (controls > printable / 128) result.binary = true;
        return result;
    }
};

const Eol = struct {
    auto: bool,
    crlf: bool,

    fn policy(s: *State, attrs: *attr.Store) ?Eol {
        const setting = s.cfg.get("core", "autocrlf");
        const input = std.ascii.eqlIgnoreCase(setting orelse "", "input");
        const automatic = ci.enabled(setting, false);
        const default_crlf = if (automatic) !input else std.ascii.eqlIgnoreCase(s.cfg.get("core", "eol") orelse "", "crlf");
        var text = attrs.get("text");
        if (text == .unspecified or (text == .value and !text.is("auto") and !text.is("input"))) text = attrs.get("crlf");
        if (text == .unset) return null;
        const eol = attrs.get("eol");
        const specified = eol.is("lf") or eol.is("crlf");
        const fallback = text != .set and !text.is("auto") and !text.is("input") and !specified;
        if (fallback and !automatic) return null;
        return .{
            .auto = text.is("auto") or fallback,
            .crlf = if (specified) eol.is("crlf") else !text.is("input") and default_crlf,
        };
    }

    fn indexCrlf(s: *State, path: Str) bool {
        const e = s.idx.find(path) orelse return false;
        if (e.stat.mode & 0o170000 != 0o100000) return false;
        const old = s.repo.readObject(&e.oid) catch return false;
        defer old.deinit(s.ctx.gpa);
        const stats = Stats.scan(old.data);
        return stats.crlf != 0 and !stats.binary;
    }

    fn normalize(p: Eol, s: *State, path: Str, data: Str, action: Action) !Str {
        const stats = Stats.scan(data);
        if (p.auto and stats.binary) return data;
        const preserve = p.auto and stats.crlf > 0 and action != .renormalize and indexCrlf(s, path);
        if (!preserve and (action == .write or action == .diff) and (if (p.crlf) stats.lf > 0 else stats.crlf > 0)) {
            const safe = s.cfg.get("core", "safecrlf") orelse "warn";
            const from: Str = if (p.crlf) "LF" else "CRLF";
            const to: Str = if (p.crlf) "CRLF" else "LF";
            if (ci.enabled(safe, false)) {
                if (action == .write and !std.ascii.eqlIgnoreCase(safe, "warn")) return s.fatal("{s} would be replaced by {s} in {s}", .{ from, to, path });
                try s.ctx.err.print("warning: in the working copy of '{s}', {s} will be replaced by {s} the next time Git touches it\n", .{ path, from, to });
            }
        }
        if (preserve or stats.crlf == 0) return data;
        return mem.replaceOwned(u8, s.ctx.gpa, data, "\r\n", "\n");
    }

    fn expand(p: Eol, s: *State, data: Str) !Str {
        if (!p.crlf) return data;
        const stats = Stats.scan(data);
        if (stats.lf == 0 or (p.auto and (stats.binary or stats.crlf != 0))) return data;
        const out = try s.ctx.gpa.alloc(u8, data.len + stats.lf);
        var n: usize = 0;
        for (data, 0..) |c, i| {
            if (c == '\n' and (i == 0 or data[i - 1] != '\r')) {
                out[n] = '\r';
                n += 1;
            }
            out[n] = c;
            n += 1;
        }
        return out;
    }
};

fn ident(s: *State, data: Str, id: ?Oid) !Str {
    var out = std.Io.Writer.Allocating.init(s.ctx.gpa);
    var pos: usize = 0;
    var start: usize = 0;
    while (mem.indexOfPos(u8, data, pos, "$Id")) |i| {
        pos = i + 3;
        if (pos == data.len) break;
        if (data[pos] == ':') {
            const end = mem.indexOfAnyPos(u8, data, pos, "$\n") orelse break;
            if (data[end] == '\n') continue;
            const field = mem.trim(u8, data[pos + 1 .. end], " \t");
            if (id != null and mem.indexOfAny(u8, field, " \t") != null) continue;
            pos = end;
        } else if (data[pos] != '$' or id == null) continue;
        try out.writer.writeAll(data[start..i]);
        if (id) |oid| {
            var buf: [64]u8 = undefined;
            try out.writer.print("$Id: {s} $", .{oid.hex(&buf)});
        } else try out.writer.writeAll("$Id$");
        pos += 1;
        start = pos;
    }
    if (start == 0) return data;
    try out.writer.writeAll(data[start..]);
    return out.written();
}

pub fn clean(s: *State, path: Str, mode: u32, raw: Str, action: Action) !Str {
    if (mode & 0o170000 != 0o100000) return raw;
    const attrs = try attr.lookup(s, path);
    var data = try filter.apply(s, path, attrs.get("filter"), raw, "clean");
    if (Eol.policy(s, attrs)) |policy| data = try policy.normalize(s, path, data, action);
    if (attrs.get("ident") == .set) data = try ident(s, data, null);
    return data;
}

pub fn smudge(s: *State, e: @import("index.zig").Entry, raw: Str) !Str {
    if (e.stat.mode & 0o170000 != 0o100000) return raw;
    const attrs = try attr.lookup(s, e.path);
    var data = raw;
    if (attrs.get("ident") == .set) data = try ident(s, data, e.oid);
    if (Eol.policy(s, attrs)) |policy| data = try policy.expand(s, data);
    return filter.apply(s, e.path, attrs.get("filter"), data, "smudge");
}
