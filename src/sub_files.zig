//! Single gitlink mv/rm. Keep the worktree recoverable until both the
//! .gitmodules edit and the caller's index lock have been published.
const std = @import("std");
const ci = @import("cmd_index.zig");
const State = ci.State;
const sub = @import("sub.zig");
const index = @import("index.zig");
const fmt = @import("checkout_branch.zig").fmt;
const wt = @import("worktree.zig");
const Str = []const u8;
const cwd = std.Io.Dir.cwd;

fn stage(s: *State, batch: *sub.Batch, m: sub.Module, to: ?Str) !void {
    const file = try batch.open(try s.workPath(".gitmodules"));
    const entry = s.idx.find(".gitmodules") orelse return error.MissingGitmodules;
    if (entry.stage != 0 or file.original == null or !entry.oid.eql(@import("object.zig").hash(s.repo.algo, .blob, file.data)))
        return s.fatal("please stage your changes to .gitmodules or stash them to proceed", .{});
    file.data = if (to) |p| try sub.change(s, file.data, m.key(s, "path"), p) else try sub.removeSection(s, file.data, m.section(s));
    entry.oid = try s.repo.writeObject(.blob, file.data);
    entry.stat = .{ .mode = 0o100644 };
    s.idx.invalidate(".gitmodules");
}
pub fn move(s: *State, lock: *index.Lock, entry: index.Entry, to: Str, dry: bool, verbose: bool) !void {
    const path = entry.path;
    try sub.checkPath(s, path);
    try sub.checkPath(s, to);
    if (entry.stage != 0 or wt.below(to, path) or s.idx.find(to) != null or try wt.trackedBelow(s, to)) return error.InvalidDestination;
    const m = (try sub.Modules.load(s)).find(path) orelse return s.fatal("could not lookup name for submodule '{s}'", .{path});
    if (dry or verbose) try s.ctx.out.print("Renaming {s} to {s}\n", .{ path, to });
    if (dry) return;
    const from = try s.workPath(path);
    const dest = try s.workPath(to);
    const io = s.ctx.io;
    var batch = sub.Batch{ .s = s };
    defer batch.deinit();
    try stage(s, &batch, m, to);
    try cwd().renamePreserve(from, cwd(), dest, io);
    errdefer cwd().renamePreserve(dest, cwd(), from, io) catch {};
    const dot = fmt(s, "{s}/.git", .{dest});
    if (try sub.kind(s, dot) == .file) {
        const dir = try m.dir(s);
        const file = try batch.open(dot);
        if (!wt.eq(std.mem.trimEnd(u8, file.data, "\r\n"), fmt(s, "gitdir: {s}", .{try sub.relative(s, from, dir)}))) return error.UnexpectedGitdir;
        file.data = fmt(s, "gitdir: {s}\n", .{try sub.relative(s, dest, dir)});
        const config = try batch.open(fmt(s, "{s}/config", .{dir}));
        config.data = try sub.change(s, config.data, "core.worktree", try sub.relative(s, dir, dest));
    }
    _ = s.idx.remove(path);
    var renamed = entry;
    renamed.path = to;
    try s.idx.put(s.ctx.gpa, renamed);
    try batch.commitIndex(lock);
}

pub fn remove(s: *State, lock: *index.Lock, entry: index.Entry, force: bool, dry: bool, quiet: bool, cached: bool) !void {
    const path = entry.path;
    if (entry.stage != 0) return error.Unmerged;
    try sub.checkPath(s, path);
    const work = try s.workPath(path);
    const exists = try sub.kind(s, work) != null;
    if (!force) {
        const parent = try wt.Head.read(s);
        const staged = if (parent.tree.find(path)) |old| !wt.same(old.*, entry) else true;
        var dirty = false;
        if (try @import("scale_gitlink.zig").head(s, path)) |actual| {
            dirty = !actual.eql(entry.oid) or (try @import("sub_diff.zig").inspect(s, path, .none, false)).dirty();
        } else if (exists) {
            var dir = try cwd().openDir(s.ctx.io, work, .{ .iterate = true, .follow_symlinks = false });
            defer dir.close(s.ctx.io);
            var it = dir.iterate();
            dirty = try it.next(s.ctx.io) != null;
        }
        if ((staged and dirty) or (!cached and (staged or dirty))) {
            const reason: Str = if (staged and dirty) "staged content different from both the\nfile and the HEAD" else if (staged) "changes staged in the index" else "local modifications";
            try s.ctx.err.print("error: the following file has {s}:\n    {s}\n", .{ reason, path });
            if (ci.enabled(s.cfg.get("advice", "rmhints"), true)) try s.ctx.err.writeAll(if (staged and dirty) "(use -f to force removal)\n" else "(use --cached to keep the file, or -f to force removal)\n");
            s.code = 1;
            return;
        }
    }
    if (!quiet) try s.ctx.out.print("rm '{s}'\n", .{path});
    if (dry) return;
    var batch = sub.Batch{ .s = s };
    defer batch.deinit();
    if (!cached) {
        const m = (try sub.Modules.load(s)).find(path);
        if (m) |module| try stage(s, &batch, module, null);
        if (try sub.kind(s, fmt(s, "{s}/.git", .{work})) == .directory) {
            try @import("sub_store.zig").absorb(s, m orelse return error.UnmappedRepository, path);
        }
    }
    _ = s.idx.remove(path);
    if (cached or !exists) return batch.commitIndex(lock);
    const backup = fmt(s, "{s}.zigit-rm.lock", .{work});
    try cwd().renamePreserve(work, cwd(), backup, s.ctx.io);
    batch.commitIndex(lock) catch |e| {
        try cwd().renamePreserve(backup, cwd(), work, s.ctx.io);
        return e;
    };
    try cwd().deleteTree(s.ctx.io, backup);
    var dir = std.fs.path.dirname(work);
    while (dir) |p| : (dir = std.fs.path.dirname(p)) {
        if (p.len <= s.root.len) break;
        cwd().deleteDir(s.ctx.io, p) catch break;
    }
}
