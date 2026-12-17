//! Verify outgoing gitlinks before the superproject sends any update commands.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;
const sub = @import("sub.zig");
const ci = @import("cmd_index.zig");
const wt = @import("worktree.zig");
const refs = @import("refs.zig");
const transport = @import("transport.zig");
const log = @import("log.zig");
const fmt = @import("checkout_branch.zig").fmt;
const Str = []const u8;

fn link(r: *Repo, tip: Oid, path: Str) !?Oid {
    return refs.treePath(r, tip, path) catch |err| switch (err) {
        error.NotFound => null,
        else => return err,
    };
}

// Only commits which introduce a different link matter. Walking the full
// outgoing range also catches a link that was reverted before the tip.
fn required(s: *ci.State, path: Str, records: []*const log.Record) ![]const Oid {
    var ids: std.ArrayList(Oid) = .empty;
    next: for (records) |rec| {
        const id = try link(s.repo, rec.tree, path) orelse continue;
        for (rec.parents) |parent| {
            if (try link(s.repo, parent, path)) |prior| if (prior.eql(id)) continue :next;
        }
        try ids.append(s.ctx.gpa, id);
    }
    return ids.items;
}

fn published(s: *ci.State, dir: Str, ids: []const Oid) !bool {
    var nested = try transport.open(s.ctx, dir);
    defer nested.deinit();
    var store = refs.Store{ .repo = &nested };
    var graph = transport.Graph{ .repo = &nested };
    defer graph.seen.deinit(s.ctx.gpa);
    var tracked = false;
    for (try store.list()) |ref| {
        if (!wt.starts(ref.name, "refs/remotes/")) continue;
        const id = ref.value.oid orelse continue;
        tracked = true;
        try graph.walk(&.{id}, true, null);
    }
    if (!tracked) return true;
    for (ids) |id| if (!graph.seen.contains(id)) return false;
    return true;
}

pub fn check(c: *Ctx, r: *Repo, mode: Str, remote: ?Str, specs: []const Str, wants: []const Oid, haves: []const Oid) !void {
    if (wt.eq(mode, "no") or !ci.enabled(mode, false) or wants.len == 0) return;
    const demand = wt.eq(mode, "on-demand");
    if (!demand and !wt.eq(mode, "check")) return error.UnsupportedOption;
    var s = try ci.initState(c, r, try std.process.currentPathAlloc(c.io, c.gpa));
    try sub.loadIndex(&s);
    const modules = try sub.Modules.load(&s);
    if (modules.items.items.len == 0) return;
    var walk = log.Walker{ .repo = r };
    for (wants) |id| try walk.include(refs.peel(r, id, .commit) catch |err| switch (err) {
        error.WrongType => continue,
        else => return err,
    });
    for (haves) |id| try walk.exclude(refs.peel(r, id, .commit) catch |err| switch (err) {
        error.WrongType => continue,
        else => return err,
    });
    const records = try walk.walk(.{});
    var missing: wt.Names = .empty;
    for (s.idx.entries.items) |e| {
        if (e.stat.mode != 0o160000 or e.stage != 0) continue;
        const m = modules.find(e.path) orelse continue;
        const ids = try required(&s, e.path, records);
        if (ids.len == 0) continue;
        try sub.checkPath(&s, e.path);
        const work = try s.workPath(e.path);
        const populated = try @import("scale_gitlink.zig").head(&s, e.path) != null;
        const dir = if (populated) fmt(&s, "{s}/.git", .{work}) else try m.dir(&s);
        if (try sub.kind(&s, dir) == null or try published(&s, dir, ids)) continue;
        if (demand and populated) {
            // Never pass an arbitrary parent URL to a child. Require the
            // same named remote or let the child choose its own default.
            var args: wt.Names = .empty;
            try args.appendSlice(c.gpa, &.{ "push", "--no-recurse-submodules", "--" });
            if (remote) |name| {
                var nested = try transport.open(c, dir);
                defer nested.deinit();
                const cfg = try refs.readConfig(&nested);
                if (cfg.get(fmt(&s, "remote.{s}", .{name}), "url") == null) return error.NoDefaultRemote;
                try args.append(c.gpa, name);
                for (specs) |spec| {
                    if (wt.starts(spec, "+") or wt.starts(spec, ":") or std.mem.indexOfScalar(u8, spec, '*') != null) return error.BadRefspec;
                    try args.append(c.gpa, spec);
                }
            }
            try c.err.print("Pushing submodule '{s}'\n", .{e.path});
            const result = try sub.child(&s, work, args.items);
            try c.out.writeAll(result.stdout);
            try c.err.writeAll(result.stderr);
            if (!sub.ok(result)) return s.fatal("failed to push all needed submodules", .{});
            if (try published(&s, dir, ids)) continue;
        }
        try missing.append(c.gpa, e.path);
    }
    if (missing.items.len == 0) return;
    try c.err.writeAll("The following submodule paths contain changes that can\nnot be found on any remote:\n");
    for (missing.items) |path| try c.err.print("  {s}\n", .{path});
    try c.err.writeAll("\nPlease try\n\n\tgit push --recurse-submodules=on-demand\n\nor cd to the path and use\n\n\tgit push\n\nto push them to a remote.\n\n");
    return s.fatal("Aborting.", .{});
}
