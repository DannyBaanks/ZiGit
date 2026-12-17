const std = @import("std");
const mem = std.mem;
const hist = @import("history.zig");
const eq = hist.eq;
const refs = @import("refs.zig");
const log = @import("log.zig");
const tag = @import("history_tag.zig");
const dates = @import("log_date.zig");
const Ctx = @import("main.zig").Ctx;
const Oid = @import("object.zig").Oid;
const Str = []const u8;
const Args = []const [:0]const u8;

pub const Diff = struct {
    flags: std.ArrayList([:0]const u8) = .empty,
    suppress: bool = false,
    full: bool = false,
    pub fn option(d: *Diff, a: mem.Allocator, v: [:0]const u8) !bool {
        if (eq(v, "-s") or eq(v, "--no-patch")) {
            d.suppress = true;
            return true;
        }
        if (eq(v, "--full-diff")) {
            d.full = true;
            return true;
        }
        for ([_]Str{ "--stat", "--shortstat", "--numstat", "--name-only", "--name-status", "-p", "--patch", "--raw", "--summary", "--no-renames", "-M", "--binary" }) |flag| {
            if (eq(flag, v)) {
                if (eq(v, "--raw")) try d.flags.append(a, "--abbrev");
                try d.flags.append(a, v);
                return true;
            }
        }
        return false;
    }
    pub fn emit(d: *Diff, ctx: *Ctx, rec: *const log.Record, show: bool, paths: Args, nul: bool, separator: bool) !void {
        if (d.suppress or (!show and d.flags.items.len == 0) or rec.parents.len > 1) return;
        const a = ctx.gpa;
        var args: std.ArrayList([:0]const u8) = .empty;
        try args.appendSlice(a, &.{ "--root", "--no-commit-id", "-r", "-M" });
        if (nul) try args.append(a, "-z");
        if (d.flags.items.len == 0) try args.append(a, "-p") else try args.appendSlice(a, d.flags.items);
        var buf: [64]u8 = undefined;
        try args.append(a, try a.dupeZ(u8, rec.oid.hex(&buf)));
        try args.append(a, "--");
        if (!d.full) try args.appendSlice(a, paths);
        var out: std.Io.Writer.Allocating = .init(a);
        var sub = ctx.*;
        sub.out = &out.writer;
        @import("cmd_diff.zig").run(&sub, "diff-tree", args.items);
        if (out.written().len == 0) return;
        if (separator) try ctx.out.writeByte('\n');
        try ctx.out.writeAll(out.written());
    }
};

pub fn object(ctx: *Ctx, s: *refs.Store, tip: hist.Tip, date: dates.Mode) !bool {
    const r = s.repo;
    var id = tip.id;
    for (0..64) |_| {
        const obj = try r.readObject(&id);
        switch (obj.kind) {
            .commit => return false,
            .blob => {
                try ctx.out.writeAll(obj.data);
                return true;
            },
            .tree => {
                try ctx.out.print("tree {s}\n\n", .{tip.name});
                var it = @import("tree.zig").iterate(r.algo, obj.data);
                while (try it.next()) |entry| {
                    try @import("cmd_index.zig").quoted(ctx.out, entry.name, true);
                    if (entry.isTree()) try ctx.out.writeByte('/');
                    try ctx.out.writeByte('\n');
                }
                return true;
            },
            .tag => {
                const start = (mem.indexOf(u8, obj.data, "\ntag ") orelse return error.BadTag) + 5;
                try ctx.out.print("tag {s}\n", .{mem.sliceTo(obj.data[start..], '\n')});
                if (tag.tagger(obj.data)) |who| try ctx.out.print("Tagger: {s} <{s}>\nDate:   {s}\n", .{ who.name, who.email, try dates.format(ctx, who.date, date) });
                try ctx.out.print("\n{s}\n", .{tag.body(obj.data)});
                if (!hist.starts(obj.data, "object ")) return error.BadTag;
                id = try Oid.parseHex(r.algo, mem.sliceTo(obj.data[7..], '\n'));
            },
        }
    }
    return error.BadTag;
}

pub fn email(ctx: *Ctx, rec: *const log.Record, hash: Str) !void {
    const w = ctx.out;
    const msg = try log.Message.parse(ctx.gpa, rec.message);
    try w.print("From {s} Mon Sep 17 00:00:00 2001\nFrom: {s} <{s}>\nDate: {s}\nSubject: [PATCH]", .{ hash, rec.author.name, rec.author.email, try dates.format(ctx, rec.author.date, .rfc) });
    var col: usize = "Subject: [PATCH]".len;
    var words = mem.tokenizeScalar(u8, msg.subject, ' ');
    while (words.next()) |word| {
        if (col + 1 + word.len > 78) {
            try w.writeByte('\n');
            col = 0;
        }
        try w.print(" {s}", .{word});
        col += 1 + word.len;
    }
    try w.print("\n\n{s}", .{msg.body});
}
pub fn notes(s: *refs.Store, id: Oid) !Str {
    const tree = (try s.follow("refs/notes/commits")).value.oid orelse return "";
    var buf: [64]u8 = undefined;
    const hex = id.hex(&buf);
    const blob = refs.treePath(s.repo, tree, hex) catch refs.treePath(s.repo, tree, s.fmt("{s}/{s}", .{ hex[0..2], hex[2..] })) catch return "";
    return (try s.repo.readObject(&blob)).data;
}
