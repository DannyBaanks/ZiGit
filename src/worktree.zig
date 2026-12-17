//! Shared worktree traversal, path selection and stat cache policy.
const std = @import("std");
const mem = std.mem;
const Dir = std.Io.Dir;
const ci = @import("cmd_index.zig");
const State = ci.State;
const index = @import("index.zig");
const ignore = @import("ignore.zig");
const refs = @import("refs.zig");
const Str = []const u8;
pub const Names = std.ArrayList(Str);

pub fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}
pub fn starts(a: Str, b: Str) bool {
    return mem.startsWith(u8, a, b);
}
pub fn less(_: void, a: Str, b: Str) bool {
    return mem.lessThan(u8, a, b);
}
pub fn below(path: Str, parent: Str) bool {
    return parent.len == 0 or (path.len > parent.len and path[parent.len] == '/' and starts(path, parent));
}
pub fn selected(paths: []const Str, name: Str) bool {
    for (paths) |path| if (eq(name, path) or below(name, path)) return true;
    return paths.len == 0;
}
pub fn trackedBelow(s: *State, path: Str) !bool {
    if (path.len == 0) return s.idx.entries.items.len != 0;
    const prefix = try mem.concat(s.ctx.gpa, u8, &.{ path, "/" });
    const n = s.idx.lower(prefix);
    return n < s.idx.entries.items.len and starts(s.idx.entries.items[n].path, prefix);
}

pub const Scan = struct {
    matcher: ignore.Matcher,
    paths: []const Str,
    all: bool = false,
    force: bool = false,
    ignored: enum { no, traditional, matching } = .no,
    adding: bool = false,
    files: Names = .empty,
    excluded: Names = .empty,

    pub fn run(self: *Scan) !void {
        try self.walk("", false);
        mem.sort(Str, self.files.items, {}, less);
        mem.sort(Str, self.excluded.items, {}, less);
    }

    fn walk(self: *Scan, prefix: Str, excluded: bool) anyerror!void {
        const s = self.matcher.s;
        const a = s.ctx.gpa;
        const io = s.ctx.io;
        var dir = Dir.cwd().openDir(io, try s.workPath(prefix), .{ .iterate = true, .follow_symlinks = false }) catch |err| {
            if (err != error.AccessDenied) return err;
            try s.ctx.err.print("warning: could not open directory '{s}': Permission denied\n", .{prefix});
            return;
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |item| {
            if (eq(item.name, ".git")) continue;
            const path = try mem.concat(a, u8, &.{ prefix, item.name });
            const directory = item.kind == .directory;
            const take = selected(self.paths, path);
            if (!take and (!directory or !selectedBelow(self.paths, path))) continue;
            if (s.idx.find(path)) |e| {
                if (!directory or e.stat.mode == 0o160000) continue;
            }
            const rule = if (excluded or self.force) null else try self.matcher.one(path, directory);
            const skip = excluded or (rule != null and !rule.?.negative);
            if (!directory) {
                if (item.kind != .file and item.kind != .sym_link) continue;
                if (!skip) try self.files.append(a, path) else if (self.ignored != .no) try self.excluded.append(a, path);
                continue;
            }
            const tracked = try trackedBelow(s, path);
            if (skip and self.ignored == .no and !tracked) continue;
            const sub = try mem.concat(a, u8, &.{ path, "/" });
            if (skip and !tracked and self.ignored == .matching and take) {
                try self.excluded.append(a, sub);
                continue;
            }
            const git = try s.workPath(try mem.concat(a, u8, &.{ sub, ".git" }));
            if (Dir.cwd().access(io, git, .{})) |_| {
                if (self.adding and !skip) {
                    try self.files.append(a, path);
                    continue;
                }
                if (!skip) try self.files.append(a, sub) else if (self.ignored != .no) try self.excluded.append(a, sub);
                continue;
            } else |_| {}
            const before = self.files.items.len;
            const ignored_before = self.excluded.items.len;
            try self.walk(sub, skip);
            if (!self.all and !tracked and take) {
                if (self.files.items.len > before) {
                    self.files.shrinkRetainingCapacity(before);
                    try self.files.append(a, sub);
                } else if (self.excluded.items.len > ignored_before and self.ignored == .traditional) {
                    self.excluded.shrinkRetainingCapacity(ignored_before);
                    try self.excluded.append(a, sub);
                }
            }
        }
    }

    fn selectedBelow(paths: []const Str, path: Str) bool {
        for (paths) |p| if (below(p, path)) return true;
        return false;
    }
};

pub const Head = struct {
    ref: refs.Ref,
    tree: index.Index = .{},

    pub fn read(s: *State) !Head {
        var store: refs.Store = .{ .repo = s.repo };
        var head: Head = .{ .ref = try store.follow("HEAD") };
        if (head.ref.value.oid) |oid| {
            var temp = s.*;
            temp.idx = .{};
            const data = ci.treeObject(s.repo, oid) catch return s.fatal("bad object HEAD", .{});
            try ci.unpack(&temp, data, "", 0);
            head.tree = temp.idx;
        }
        return head;
    }
};

pub fn stat(s: *State, e: *index.Entry) !?index.Stat {
    const st = s.stat(e.path, e) catch |err| switch (err) {
        error.BeyondLink, error.UnsupportedFile => return null,
        else => return err,
    } orelse return null;
    if (st.mode == 0o040000 and e.stat.mode != 0o160000) return null;
    return st;
}

pub fn same(a: index.Entry, b: index.Entry) bool {
    return a.stat.mode == b.stat.mode and a.oid.eql(b.oid);
}

// Entries as new as the index can be rewritten within one timestamp tick.
// Verify those contents even on a full stat hit. Size zero also represents
// an entry smudged on an earlier index write.
pub fn racy(st: index.Stat, stamp: i96) bool {
    // The Git 2.43 Linux oracle compares whole seconds for this test.
    return stamp != 0 and st.mtime != 0 and st.mtime >= @divFloor(stamp, std.time.ns_per_s);
}

pub fn modified(s: *State, e: index.Entry, now: index.Stat, stamp: i96) !bool {
    const old = e.stat;
    if (old.mode == 0o160000) return false;
    if (old.mode != now.mode or e.flags & index.intent != 0) return true;
    if (old.size != 0 and old.size != now.size) return true;
    if (!racy(old, stamp) and mem.eql(u32, &.{ old.mtime, old.mtime_ns, old.size, old.ino, old.uid, old.gid }, &.{ now.mtime, now.mtime_ns, now.size, now.ino, now.uid, now.gid }) and
        (!ci.enabled(s.cfg.get("core", "trustctime"), true) or (old.ctime == now.ctime and old.ctime_ns == now.ctime_ns))) return false;
    return s.changed(e, now);
}

// Literal path verification for ls-files --error-unmatch, used to check
// the index after staging and removal.
pub fn checkTracked(s: *State, paths: []const Str) !void {
    for (paths) |path| {
        if (s.idx.find(path) != null or try trackedBelow(s, path)) continue;
        try s.ctx.err.print("error: pathspec '{s}' did not match any file(s) known to git\n", .{path});
        s.code = 1;
    }
    if (s.code != 0) try s.ctx.err.writeAll("Did you forget to 'git add'?\n");
}
