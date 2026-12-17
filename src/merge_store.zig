//! Hold the index lock through planning. Stage worktree and state files
//! beside their destinations, keeping hard links for rollback until the
//! ref transaction has succeeded.
const std = @import("std");
const ci = @import("cmd_index.zig");
const index = @import("index.zig");
const checkout = @import("cmd_checkout.zig");
const refs = @import("refs.zig");
const State = ci.State;
const Str = []const u8;
const cwd = std.Io.Dir.cwd;
fn fmt(s: *State, comptime format: Str, args: anytype) Str {
    return std.fmt.allocPrint(s.ctx.gpa, format, args) catch @panic("out of memory");
}
const Change = struct {
    dest: Str,
    temp: Str,
    backup: Str,
    remove: bool = false,
    saved: bool = false,
    published: bool = false,
    refresh: ?Str = null,
};
pub const Batch = struct {
    s: *State,
    lock: ?index.Lock = null,
    files: std.ArrayList(Change) = .empty,
    dirs: std.ArrayList(Str) = .empty,
    done: bool = false,
    force_log: bool = false,
    atomic_refs: bool = false,
    reset_log: ?@import("object.zig").Oid = null,

    pub fn begin(s: *State) !Batch {
        const c = s.ctx;
        const path = c.env.get("GIT_INDEX_FILE") orelse fmt(s, "{s}/index", .{s.repo.path});
        const name = fmt(s, "{s}.lock", .{path});
        var lock = index.Lock.acquire(c.io, name, path) catch return ci.lockFailed(s, name);
        errdefer lock.deinit(c.io);
        const data = cwd().readFileAlloc(c.io, path, c.gpa, .unlimited) catch |e| if (e == error.FileNotFound) null else return e;
        s.idx = if (data) |bytes| try index.Index.decode(c.gpa, s.repo.algo, bytes, c.err) else .{ .version = try s.initialVersion() };
        return .{ .s = s, .lock = lock };
    }
    pub fn deinit(b: *Batch) void {
        const io = b.s.ctx.io;
        while (b.files.pop()) |f| {
            if (!b.done and f.published) {
                if (f.saved) cwd().rename(f.backup, cwd(), f.dest, io) catch continue else cwd().deleteFile(io, f.dest) catch {};
            } else if (f.saved) cwd().deleteFile(io, f.backup) catch {};
            if (!f.published or f.remove) cwd().deleteFile(io, f.temp) catch {};
        }
        if (b.lock) |*lock| lock.deinit(io);
        if (!b.done) while (b.dirs.pop()) |d| cwd().deleteDir(io, d) catch {};
    }
    fn change(b: *Batch, dest: Str) Change {
        const temp = fmt(b.s, "{s}.lock", .{dest});
        return .{ .dest = dest, .temp = temp, .backup = fmt(b.s, "{s}.orig", .{temp}) };
    }
    fn parents(b: *Batch, root: Str, dest: Str) !void {
        const s = b.s;
        for (dest, 0..) |ch, i| {
            if (ch != '/' or i <= root.len) continue;
            const dir = dest[0..i];
            const st = cwd().statFile(s.ctx.io, dir, .{ .follow_symlinks = false }) catch |e| {
                if (e != error.FileNotFound) return e;
                try b.dirs.append(s.ctx.gpa, dir);
                try cwd().createDir(s.ctx.io, dir, .default_dir);
                continue;
            };
            if (st.kind != .directory) return error.NotDir;
        }
    }
    fn stage(b: *Batch, f: Change, data: ?Str) !void {
        const c = b.s.ctx;
        var lock = try index.Lock.acquire(c.io, f.temp, f.dest);
        defer lock.deinit(c.io);
        if (data) |bytes| try lock.file.writeStreamingAll(c.io, bytes);
        try b.files.append(c.gpa, f);
        lock.committed = true; // ownership of the pending rename moves to Batch
    }
    pub fn state(b: *Batch, name: Str, data: ?Str) !void {
        const s = b.s;
        if (data == null) s.repo.dir.access(s.ctx.io, name, .{}) catch |e| if (e == error.FileNotFound) return else return e;
        const dest = fmt(s, "{s}/{s}", .{ s.repo.path, name });
        try b.parents(s.repo.path, dest);
        var f = b.change(dest);
        f.remove = data == null;
        try b.stage(f, data);
    }
    pub fn work(b: *Batch, path: Str, next: ?*index.Entry, force: bool, dry: bool) !void {
        const s = b.s;
        const old = s.idx.find(path);
        if (!force and checkout.same(old, next)) return;
        const st = try s.stat(path, old);
        if (st) |info| {
            if (info.mode == 0o040000) return error.DirectoryConflict;
            if (old == null or (!force and try s.changed(old.?.*, st))) {
                try s.ctx.err.print("error: {s} '{s}' {s}. Cannot merge.\n", .{ if (old == null) "Untracked working tree file" else "Entry", path, if (old == null) "would be overwritten by merge" else "not uptodate" });
                return error.Reported;
            }
        }
        if (dry or (next == null and st == null)) return;
        const dest = try s.workPath(path);
        try b.parents(s.root, dest);
        var f = b.change(dest);
        if (next) |e| {
            if (e.stat.mode == 0o160000) return error.UnsupportedGitlink;
            try checkout.materialize(s, e.*, f.temp, false, false);
            errdefer cwd().deleteFile(s.ctx.io, f.temp) catch {};
            f.refresh = path;
            try b.files.append(s.ctx.gpa, f);
        } else {
            f.remove = true;
            try b.stage(f, null);
        }
    }
    // Patch contents need not be objects (worktree-only apply and rejects).
    pub fn workBytes(b: *Batch, path: Str, data: ?Str, mode: u32, refresh: bool) !void {
        const s = b.s;
        const dest = try s.workPath(path);
        try b.parents(s.root, dest);
        var f = b.change(dest);
        f.remove = data == null;
        if (refresh) f.refresh = path;
        if (data) |bytes| {
            if (mode == 0o120000 and ci.enabled(s.cfg.get("core", "symlinks"), true)) {
                if (std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidLink;
                try cwd().symLink(s.ctx.io, bytes, f.temp, .{});
            } else {
                const file = try cwd().createFile(s.ctx.io, f.temp, .{ .exclusive = true, .permissions = if (mode == 0o100755) .executable_file else .default_file });
                defer file.close(s.ctx.io);
                errdefer cwd().deleteFile(s.ctx.io, f.temp) catch {};
                try file.writeStreamingAll(s.ctx.io, bytes);
            }
            errdefer cwd().deleteFile(s.ctx.io, f.temp) catch {};
            try b.files.append(s.ctx.gpa, f);
        } else try b.stage(f, null);
    }
    fn publish(b: *Batch, f: *Change) !void {
        const io = b.s.ctx.io;
        if (cwd().hardLink(f.dest, cwd(), f.backup, io, .{})) f.saved = true else |e| if (e != error.FileNotFound) return e;
        if (f.remove) try cwd().deleteFile(io, f.dest) else try cwd().rename(f.temp, cwd(), f.dest, io);
        f.published = true;
        if (f.refresh) |path| if (b.s.idx.find(path)) |entry| {
            if (entry.stage == 0) try checkout.refresh(b.s, entry);
        };
    }
    pub fn finish(b: *Batch, msg: Str, updates: []const refs.Update) !void {
        const s = b.s;
        const c = s.ctx;
        var tx = if (updates.len > 0 or b.reset_log != null) try @import("cmd_refs.zig").transaction(c, s.repo, msg, b.force_log) else null;
        defer if (tx) |*t| t.deinit();
        if (tx) |*t| {
            try t.prepare(updates);
            if (b.reset_log) |head| try t.stageResetLog(head);
        }
        for (b.files.items) |*f| try b.publish(f);
        if (b.lock) |*lock| {
            try lock.file.writeStreamingAll(c.io, try s.idx.encode(c.gpa, s.repo.algo));
            try b.files.append(c.gpa, b.change(lock.dest));
            try b.publish(&b.files.items[b.files.items.len - 1]);
            lock.committed = true;
        }
        if (tx) |*t| {
            if (b.atomic_refs or b.force_log or b.reset_log != null) try t.commitAtomic() else try t.commit();
        }
        b.done = true;
        // Release backup links before a follow-up transaction (e.g. rerere).
        b.deinit();
        b.lock = null;
    }
};
