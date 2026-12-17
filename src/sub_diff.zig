//! Worktree dirtiness is distinct from a changed gitlink object id.
const std = @import("std");
const sub = @import("sub.zig");
const wt = @import("worktree.zig");
const State = @import("cmd_index.zig").State;
const Str = []const u8;
const eq = wt.eq;
const fmt = @import("checkout_branch.zig").fmt;
const Range = @import("sub_summary.zig").Range;
pub const Ignore = enum { none, dirty, untracked, all };
pub const Format = enum { short, log, diff };
pub fn mode(s: *State, path: Str, explicit: ?Ignore, fallback: Ignore) !Ignore {
    if (explicit) |v| return v;
    var setting = s.cfg.get("diff", "ignoresubmodules");
    const ms = sub.Modules.load(s) catch |e| switch (e) {
        error.BadConfig => sub.Modules{},
        else => return e,
    };
    if (ms.find(path)) |m| setting = m.local(s, "ignore") orelse m.ignore orelse setting;
    return std.meta.stringToEnum(Ignore, setting orelse "") orelse fallback;
}

pub const Dirty = struct {
    changed: bool = false,
    modified: bool = false,
    untracked: bool = false,
    pub fn dirty(d: Dirty) bool {
        return d.modified or d.untracked;
    }
    pub fn code(d: Dirty) [4]u8 {
        return .{ 'S', if (d.changed) 'C' else '.', if (d.modified) 'M' else '.', if (d.untracked) 'U' else '.' };
    }
    pub fn suffix(d: Dirty, s: *State) !Str {
        var labels: wt.Names = .empty;
        if (d.changed) try labels.append(s.ctx.gpa, "new commits");
        if (d.modified) try labels.append(s.ctx.gpa, "modified content");
        if (d.untracked) try labels.append(s.ctx.gpa, "untracked content");
        if (labels.items.len == 0) return "";
        return fmt(s, " ({s})", .{try std.mem.join(s.ctx.gpa, ", ", labels.items)});
    }
};

pub fn inspect(s: *State, path: Str, ignore: Ignore, no_untracked: bool) !Dirty {
    if (ignore == .all or ignore == .dirty) return .{};
    const work = try s.workPath(path);
    const omit = ignore == .untracked or no_untracked;
    const result = try sub.child(s, work, &.{ "status", "--porcelain=v2", if (omit) "-uno" else "-unormal" });
    if (!sub.ok(result)) return s.fatal("'git status --porcelain=2' failed in submodule {s}", .{path});
    var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    var d = Dirty{};
    while (lines.next()) |line| {
        if (line[0] == '?' or (line.len > 9 and eq(line[0..9], "1 .M S..U"))) d.untracked = !omit else d.modified = true;
    }
    return d;
}

pub fn patch(s: *State, c: @import("diff_output.zig").Change, format: Format) !void {
    const p = c.path();
    const w = s.ctx.out;
    const old = c.old.oid;
    const new = c.new.oid;
    const x = sub.hex(s, old)[0..7];
    const y = sub.hex(s, new)[0..7];
    if (c.new.sub.untracked) try w.print("Submodule {s} contains untracked content\n", .{p});
    if (c.new.sub.modified) try w.print("Submodule {s} contains modified content\n", .{p});
    const work = try s.workPath(p);
    const dot = fmt(s, "{s}/.git", .{work});
    if (c.old.mode == 0 or c.new.mode == 0) {
        try w.print("Submodule {s} {s}...{s} ({s})\n", .{ p, x, y, if (c.old.mode == 0) @as(Str, "new submodule") else "submodule deleted" });
        return;
    }
    if (!old.eql(new)) {
        var r = @import("transport.zig").open(s.ctx, dot) catch return w.print("Submodule {s} {s}...{s} (commits not present)\n", .{ p, x, y });
        defer r.deinit();
        const range = Range.init(&r, old, new, true) catch return w.print("Submodule {s} {s}...{s} (commits not present)\n", .{ p, x, y });
        try w.print("Submodule {s} {s}{s}{s}{s}:\n", .{ p, x, if (range.left.len != 0 and range.right.len != 0) @as(Str, "...") else "..", y, if (range.right.len == 0) @as(Str, " (rewind)") else "" });
        if (format == .log) try range.print(w, s.ctx.gpa, range.count());
    }
    if (format == .diff) {
        const src = fmt(s, "--src-prefix=a/{s}/", .{p});
        const dst = fmt(s, "--dst-prefix=b/{s}/", .{p});
        const args = [_]Str{ "diff", src, dst, sub.hex(s, old), sub.hex(s, new) };
        try sub.relay(s, try sub.child(s, work, args[0..if (c.new.sub.modified) @as(usize, 4) else 5]));
    }
}

pub fn summaries(s: *State) !void {
    const setting = s.cfg.get("status", "submodulesummary") orelse return;
    const n = std.fmt.parseInt(i32, setting, 10) catch if (@import("cmd_index.zig").enabled(setting, false)) @as(i32, -1) else 0;
    if (n == 0) return;
    for ([_]bool{ true, false }) |cached| {
        var out = std.Io.Writer.Allocating.init(s.ctx.gpa);
        var ctx = s.ctx.*;
        ctx.out = &out.writer;
        var temp = s.*;
        temp.ctx = &ctx;
        try @import("sub_summary.zig").run(&temp, .{ .cached = cached, .files = !cached, .limit = if (n > 0) @intCast(n) else std.math.maxInt(usize) });
        if (out.written().len > 0) try s.ctx.out.print("Submodule{s}\n\n{s}", .{ if (cached) @as(Str, " changes to be committed:") else "s changed but not updated:", out.written() });
    }
}
