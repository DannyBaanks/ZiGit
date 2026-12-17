//! Stable IDs add each per-file digest as a little-endian integer.
// Hunk lengths delimit content so mail signatures do not affect the ID.
const std = @import("std");
const mem = std.mem;
const patch = @import("patch.zig");
const State = @import("cmd_index.zig").State;
const Str = []const u8;
const starts = patch.starts;
const eq = patch.eq;
const Mode = enum { stable, unstable, verbatim };
fn count(text: Str) usize {
    const comma = mem.indexOfScalar(u8, text, ',') orelse return 1;
    return std.fmt.parseInt(u32, text[comma + 1 ..], 10) catch 0;
}
fn digest(comptime Hash: type, data: Str, mode: Mode) ?[Hash.digest_length]u8 {
    const Int = @Int(.unsigned, Hash.digest_length * 8);
    var sum: Int = 0;
    var hash = Hash.init(.{});
    var active = false;
    var header = false;
    var before: usize = 0;
    var after: usize = 0;
    var ids: Str = "";
    var it = mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        const binary = header and (eq(line, "GIT binary patch") or starts(line, "Binary files "));
        if (starts(line, "diff ")) {
            if (active and mode != .unstable and !header) {
                sum +%= mem.readInt(Int, &hash.finalResult(), .little);
                hash = Hash.init(.{});
            }
            active = true;
            header = true;
            before = 0;
            after = 0;
            ids = "";
        } else if (!active) continue else if (header and starts(line, "index ")) {
            var parts = mem.tokenizeScalar(u8, line[6..], ' ');
            ids = parts.next() orelse "";
            continue;
        } else if (binary) {
            var parts = mem.tokenizeScalar(u8, ids, '.');
            while (parts.next()) |id| hash.update(id);
            if (mode != .unstable) {
                sum +%= mem.readInt(Int, &hash.finalResult(), .little);
                hash = Hash.init(.{});
            }
            header = false;
            continue;
        } else if (starts(line, "@@ -")) {
            var fields = mem.tokenizeScalar(u8, line[3..], ' ');
            before = count(fields.next() orelse "");
            after = count(fields.next() orelse "");
            header = false;
            continue;
        } else if (starts(line, "\\ ")) {
            if (mode != .verbatim) continue;
        } else if (header) {
            if (starts(line, "+++ ")) {
                header = false;
            } else if (!starts(line, "--- ") and (line.len == 0 or !std.ascii.isAlphabetic(line[0]))) {
                header = false;
                continue;
            }
        } else if (before != 0 or after != 0) {
            if (!starts(line, "+")) before -|= 1;
            if (!starts(line, "-")) after -|= 1;
        } else continue;
        if (mode == .verbatim) {
            hash.update(line);
            if (it.index != null) hash.update("\n");
        } else {
            var tokens = mem.tokenizeAny(u8, line, " \t\r\x0b\x0c");
            while (tokens.next()) |token| hash.update(token);
        }
    }
    if (!active) return null;
    sum +%= mem.readInt(Int, &hash.finalResult(), .little);
    var result: [Hash.digest_length]u8 = undefined;
    mem.writeInt(Int, &result, sum, .little);
    return result;
}
pub fn stable(data: Str) ?[20]u8 {
    return digest(std.crypto.hash.Sha1, data, .stable);
}
fn emit(s: *State, data: Str, id: Str, mode: Mode) !void {
    if (id.len == 64) {
        if (digest(std.crypto.hash.sha2.Sha256, data, mode)) |hash| try s.ctx.out.print("{x} {s}\n", .{ &hash, id });
    } else if (digest(std.crypto.hash.Sha1, data, mode)) |hash| try s.ctx.out.print("{x} {s}\n", .{ &hash, id });
}
pub fn run(s: *State, args: []const [:0]const u8, repository: bool) !u8 {
    const c = s.ctx;
    const enabled = @import("cmd_index.zig").enabled;
    var mode: Mode = if (enabled(s.cfg.get("patchid", "verbatim"), false)) .verbatim else if (enabled(s.cfg.get("patchid", "stable"), false)) .stable else .unstable;
    for (args, 0..) |arg, i| {
        if (!starts(arg, "--")) return error.Usage;
        mode = std.meta.stringToEnum(Mode, arg[2..]) orelse return error.Usage;
        if (i > 0 and !eq(arg, args[0])) {
            try c.err.print("error: {s} is incompatible with {s}\n", .{ arg, args[0] });
            return 129;
        }
    }
    const data = c.readStdin();
    const len: usize = if (repository) s.repo.algo.hexLen() else 40;
    var id: Str = ("0" ** 64)[0..len];
    var start: usize = 0;
    var lines = mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const h = if (starts(line, "commit ")) line[7..] else if (starts(line, "From ")) line[5..] else line;
        if (h.len < len or mem.indexOfNone(u8, h[0..len], "0123456789abcdefABCDEF") != null) continue;
        const at = line.ptr - data.ptr;
        try emit(s, data[start..at], id, mode);
        id = h[0..len];
        start = at;
    }
    try emit(s, data[start..], id, mode);
    return 0;
}
