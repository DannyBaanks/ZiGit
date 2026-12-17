const std = @import("std");
const ci = @import("cmd_index.zig");
const index = @import("index.zig");
const co = @import("cmd_checkout.zig");
const Batch = @import("merge_store.zig").Batch;
const State = ci.State;
const Str = []const u8;
const Entry = index.Entry;
const Index = index.Index;
const same = co.same;
const fmt = @import("checkout_branch.zig").fmt;

pub fn stages(s: *State, result: *Index, files: [3]?*Entry) !void {
    for (files, 1..) |item, n| if (item) |e| {
        var copy = e.*;
        copy.stage = @intCast(n);
        try result.put(s.ctx.gpa, copy);
    };
}
fn collision(s: *State, tree: Index, path: Str) bool {
    for (path, 0..) |c, i| if (c == '/' and tree.find(path[0..i]) != null) return true;
    const prefix = fmt(s, "{s}/", .{path});
    const i = tree.lower(prefix);
    return i < tree.entries.items.len and std.mem.startsWith(u8, tree.entries.items[i].path, prefix);
}

pub fn read(s: *State, args: []const [:0]const u8) !void {
    var trees: [3]Index = undefined;
    var n: usize = 0;
    var multi = false;
    var work = false;
    var ignore = false;
    var dry = false;
    var aggressive = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--aggressive")) {
            aggressive = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            for (arg[1..]) |c| switch (c) {
                'm' => multi = true,
                'u' => work = true,
                'n' => dry = true,
                'i' => ignore = true,
                else => return s.usage("read-tree"),
            };
        } else {
            if (n == 3) return s.usage("read-tree");
            trees[n] = try co.tree(s, arg);
            n += 1;
        }
    }
    if (!multi) return s.fatal("-{s} is meaningless without -m, --reset, or --prefix", .{if (work) "u" else "i"});
    if (work and @import("refs.zig").boolean(s.cfg.get("core", "bare"), false) and s.ctx.env.get("GIT_WORK_TREE") == null) return s.fatal("this operation must be run in a work tree", .{});
    if (n != 3 or (work and ignore)) return s.usage("read-tree");
    var batch = try Batch.begin(s);
    defer batch.deinit();
    var result = Index{ .version = s.idx.version };
    for (try co.unionPaths(s, &.{ s.idx, trees[0], trees[1], trees[2] })) |path| {
        const old = s.idx.find(path);
        const b = trees[0].find(path);
        const l = trees[1].find(path);
        const r = trees[2].find(path);
        const df = (l != null and collision(s, trees[2], path)) or (r != null and collision(s, trees[1], path));
        const collapse = !df and ((l != null and same(l, r)) or (b == null and (l == null or r == null)) or (l != null and r != null and (same(l, b) or same(r, b))) or (aggressive and (same(l, r) or same(l, b) or same(r, b))));
        const next = if (same(l, b)) r else l;
        if (old) |e| {
            if (e.stage != 0) return s.fatal("You need to resolve your current index first", .{});
            if (!same(l, old) and !(collapse and same(next, old))) {
                try s.ctx.err.print("error: Entry '{s}' would be overwritten by merge. Cannot merge.\n", .{path});
                return error.Reported;
            }
            if (!ignore and (!collapse or !same(old, next))) if (try s.stat(path, e)) |st| {
                if (try s.changed(e.*, st)) {
                    try s.ctx.err.print("error: Entry '{s}' not uptodate. Cannot merge.\n", .{path});
                    return error.Reported;
                }
            };
        }
        if (collapse) {
            if (work) try batch.work(path, next, false, dry);
            if (next) |e| try result.put(s.ctx.gpa, if (same(old, next)) old.?.* else e.*);
        } else try stages(s, &result, .{ b, l, r });
    }
    if (dry) return;
    s.idx = result;
    try batch.finish("", &.{});
}
