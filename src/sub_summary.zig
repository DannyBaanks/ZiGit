//! Compare nested histories without treating gitlinks as superproject objects.
const std = @import("std");
const wt = @import("worktree.zig");
const co = @import("cmd_checkout.zig");
const log = @import("log.zig");
const sub = @import("sub.zig");
const index = @import("index.zig");
const refs = @import("refs.zig");
const State = @import("cmd_index.zig").State;
const Oid = @import("object.zig").Oid;
const Repo = @import("repo.zig").Repo;
const Str = []const u8;
const fmt = @import("checkout_branch.zig").fmt;
const eq = wt.eq;
const link = 0o160000;

pub const Range = struct {
    left: []*const log.Record = &.{},
    right: []*const log.Record = &.{},

    pub fn init(r: *Repo, old: ?Oid, new: ?Oid, first: bool) !Range {
        return .{ .left = try side(r, old, new, first), .right = try side(r, new, old, first) };
    }
    fn side(r: *Repo, tip: ?Oid, base: ?Oid, first: bool) ![]*const log.Record {
        var walk = log.Walker{ .repo = r };
        try walk.include(tip orelse return &.{});
        if (base) |id| try walk.exclude(id);
        return walk.walk(.{ .first_parent = first });
    }
    pub fn count(self: Range) usize {
        return self.left.len + self.right.len;
    }
    pub fn print(self: Range, w: *std.Io.Writer, a: std.mem.Allocator, limit: usize) !void {
        var i: usize = 0;
        var j: usize = 0;
        while (i + j < @min(limit, self.count())) {
            const left = j == self.right.len or (i < self.left.len and self.left[i].time > self.right[j].time);
            const rec = if (left) self.left[i] else self.right[j];
            if (left) i += 1 else j += 1;
            try w.print("  {c} {s}\n", .{ if (left) @as(u8, '<') else '>', (try log.Message.parse(a, rec.message)).subject });
        }
    }
};

pub fn run(s: *State, o: @import("cmd_sub.zig").Options) !void {
    var args = o.args;
    var base: Str = "HEAD";
    if (args.len > 0 and !o.files) {
        if (refs.resolve(s.repo, args[0], null)) |_| {
            base = args[0];
            args = args[1..];
        } else |_| {}
    }
    if (o.files and o.cached) return s.fatal("options '--cached' and '--files' cannot be used together", .{});
    if (o.limit == 0) return;
    const before = if (o.files) s.idx else if (refs.resolve(s.repo, base, null)) |_| try co.tree(s, base) else |_| index.Index{};
    var paths: wt.Names = .empty;
    for (args) |arg| if (!eq(arg, "--")) {
        try paths.append(s.ctx.gpa, std.mem.trimEnd(u8, try s.normalize(arg), "/"));
    };
    const w = s.ctx.out;
    for (try co.unionPaths(s, &.{ before, s.idx })) |path| {
        if (!wt.selected(paths.items, path)) continue;
        const old = before.find(path);
        const staged = s.idx.find(path);
        const a = if (old) |entry| entry.stat.mode else 0;
        var b = if (staged) |entry| entry.stat.mode else 0;
        if (a != link and b != link and (o.cached or b == 0)) continue;
        var id: ?Oid = if (staged) |entry| entry.oid else null;
        if (!o.cached and staged != null) {
            const st = try s.stat(path, null);
            if (st == null) {
                b = 0;
                id = null;
            } else if (st.?.mode == 0o040000) {
                if (try @import("scale_gitlink.zig").head(s, path)) |current| {
                    b = link;
                    id = current;
                }
            } else if (a == link or b == link) {
                b = st.?.mode;
                id = @import("object.zig").hash(s.repo.algo, .blob, try s.content(path, b));
            }
        }
        if (a != link and b != link) continue;
        if (a == b and id.?.eql(old.?.oid)) continue;
        const name = if (s.prefix.len != 0) try sub.relative(s, s.prefix, path) else path;
        const x = if (old) |entry| sub.hex(s, entry.oid)[0..7] else "0000000";
        const y = if (id) |oid| sub.hex(s, oid)[0..7] else "0000000";
        try w.print("* {s} {s}", .{ name, x });
        if (a != 0 and b != 0 and a != b) {
            try w.print("({s})->{s}({s})", .{ if (a == link) @as(Str, "submodule") else "blob", y, if (b == link) @as(Str, "submodule") else "blob" });
        } else try w.print("...{s}", .{y});
        const dot = fmt(s, "{s}/{s}/.git", .{ s.root, path });
        var r = @import("transport.zig").open(s.ctx, dot) catch {
            try w.writeAll(":\n\n");
            continue;
        };
        defer r.deinit();
        const from = if (a == link) old.?.oid else null;
        const to = if (b == link) id else null;
        const range = Range.init(&r, from, to, false) catch {
            const missing = if (from != null and !r.hasObject(&from.?)) from.? else to orelse from.?;
            try w.print(":\n  Warn: {s} doesn't contain commit {s}\n\n", .{ name, sub.hex(s, missing) });
            continue;
        };
        try w.print(" ({d}):\n", .{range.count()});
        try range.print(w, s.ctx.gpa, if (from == null or to == null) 1 else o.limit);
        try w.writeByte('\n');
    }
}
