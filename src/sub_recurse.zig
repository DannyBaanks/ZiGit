const std = @import("std");
const sub = @import("sub.zig");
const ci = @import("cmd_index.zig");
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const refs = @import("refs.zig");
const wt = @import("worktree.zig");
const eq = wt.eq;
const fmt = @import("checkout_branch.zig").fmt;
const Str = []const u8;

pub fn fetch(c: *Ctx, r: *Repo, updates: []const refs.Update, explicit: ?Str, quiet: bool, no_head: bool) !void {
    if (explicit != null and !ci.enabled(explicit, false)) return;
    if (r.gitfile_root == null and !eq(std.fs.path.basename(r.path), ".git")) return;
    var s = try ci.initState(c, r, try std.process.currentPathAlloc(c.io, c.gpa));
    if (try sub.kind(&s, try s.workPath(".gitmodules")) != .file) return;
    s.cfg = try @import("cmd_config.zig").read(c, r);
    const default = s.cfg.get("fetch", "recursesubmodules") orelse s.cfg.get("submodule", "recurse") orelse c.env.get("ZIGIT_FETCH_RECURSE") orelse "on-demand";
    const modules = try sub.Modules.load(&s);
    try sub.loadIndex(&s);
    const prefix = c.env.get("ZIGIT_FETCH_PREFIX") orelse "";
    if (std.mem.countScalar(u8, prefix, '/') > 64) return error.ExcessiveRecursion;
    for (s.idx.entries.items) |e| {
        if (e.stat.mode != 0o160000 or e.stage != 0) continue;
        const m = modules.find(e.path) orelse continue;
        const mode = explicit orelse m.local(&s, "fetchrecursesubmodules") orelse m.fetch orelse default;
        if (!ci.enabled(mode, false)) continue;
        try sub.checkPath(&s, e.path);
        const work = try s.workPath(e.path);
        const populated = try @import("scale_gitlink.zig").head(&s, e.path) != null;
        const dir = if (populated) fmt(&s, "{s}/.git", .{work}) else try m.dir(&s);
        if (try sub.kind(&s, dir) == null) continue;
        if (eq(mode, "on-demand")) {
            if (updates.len == 0) continue;
            var nested = try @import("transport.zig").open(c, dir);
            defer nested.deinit();
            for (updates) |change| {
                const tip = change.new orelse continue;
                const target = refs.treePath(r, tip, e.path) catch continue;
                if (!nested.hasObject(&target)) break;
            } else continue;
        }
        const display = fmt(&s, "{s}{s}", .{ prefix, e.path });
        if (!quiet) try c.err.print("Fetching submodule {s}\n", .{display});
        var env = try sub.environment(&s);
        try env.put("ZIGIT_FETCH_PREFIX", fmt(&s, "{s}/", .{display}));
        try env.put("ZIGIT_FETCH_RECURSE", mode);
        var ctx = c.*;
        ctx.env = &env;
        var child = s;
        child.ctx = &ctx;
        var args: wt.Names = .empty;
        if (!populated) try args.append(c.gpa, fmt(&s, "--git-dir={s}", .{dir}));
        try args.append(c.gpa, "fetch");
        if (explicit) |v| try args.append(c.gpa, fmt(&s, "--recurse-submodules={s}", .{v}));
        if (quiet) try args.append(c.gpa, "-q");
        if (no_head) try args.append(c.gpa, "--no-write-fetch-head");
        const result = try sub.child(&child, if (populated) work else s.root, args.items);
        try sub.relay(&s, result);
    }
}

pub fn tracking(c: *Ctx, r: *Repo, updates: []const refs.Update) !void {
    for (updates) |change| {
        if (!wt.starts(change.name, "refs/remotes/")) continue;
        const a = change.old orelse continue;
        const b = change.new orelse continue;
        if (std.mem.allEqual(u8, a.bytes(), 0) or std.mem.allEqual(u8, b.bytes(), 0)) continue;
        const dest = change.name[13..];
        const slash = std.mem.indexOfScalar(u8, dest, '/') orelse continue;
        var left: [64]u8 = undefined;
        var right: [64]u8 = undefined;
        try c.err.print("   {s}..{s}  {s:<10} -> {s}\n", .{ refs.abbrev(r, a, 7, &left), refs.abbrev(r, b, 7, &right), dest[slash + 1 ..], dest });
    }
}

// Transition populated, active modules after superproject obstruction checks.
// read-tree preserves local modifications on a normal two-tree transition.
// Only a forced checkout or hard reset requests destructive replacement.
pub fn checkout(s: *ci.State, target: @import("index.zig").Index, force: bool) !void {
    var modules: ?sub.Modules = null;
    for (target.entries.items) |entry| {
        if (entry.stat.mode != 0o160000 or entry.stage != 0) continue;
        if (modules == null) modules = try sub.Modules.load(s);
        const m = modules.?.find(entry.path) orelse continue;
        if (!try m.active(s)) continue;
        try sub.checkPath(s, entry.path);
        const actual = try @import("scale_gitlink.zig").head(s, entry.path) orelse continue;
        if (!force and actual.eql(entry.oid)) continue;
        const work = try s.workPath(entry.path);
        const id = sub.hex(s, entry.oid);
        const result = try sub.child(s, work, if (force)
            &.{ "read-tree", "--recurse-submodules", "--reset", "-u", id }
        else
            &.{ "read-tree", "--recurse-submodules", "-m", "-u", "HEAD", id });
        try sub.relay(s, result);
        try sub.relay(s, try sub.child(s, work, &.{ "update-ref", "--no-deref", "HEAD", id }));
    }
}
