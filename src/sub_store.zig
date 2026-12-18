//! Publication of gitlinks, .git files and their reciprocal core.worktree.
const std = @import("std");
const sub = @import("sub.zig");
const Module = sub.Module;
const Options = @import("cmd_sub.zig").Options;
const State = @import("cmd_index.zig").State;
const index = @import("index.zig");
const wt = @import("worktree.zig");
const eq = wt.eq;
const starts = wt.starts;
const fmt = @import("checkout_branch.zig").fmt;
const head = @import("scale_gitlink.zig").head;
const cwd = std.Io.Dir.cwd;
const Str = []const u8;

fn marker(s: *State, work: Str, dir: Str) !Str {
    return fmt(s, "gitdir: {s}\n", .{try sub.relative(s, work, dir)});
}

pub fn absorb(s: *State, m: Module, display: ?Str) !void {
    const io = s.ctx.io;
    const work = try s.workPath(m.path);
    const dot = fmt(s, "{s}/.git", .{work});
    if (try sub.kind(s, dot) != .directory) return;
    if (try sub.kind(s, fmt(s, "{s}/worktrees", .{dot})) != null) return s.fatal("refusing to move '{s}' with linked worktrees", .{dot});
    const dest = try m.dir(s);
    if (try sub.kind(s, dest) != null) return error.ModuleExists;
    if (try head(s, m.path) == null) return error.InvalidRepository;
    const old = fmt(s, "{s}/config", .{dot});
    const new = fmt(s, "{s}/config", .{dest});
    // Prepare both files before moving anything. The config lock moves with
    // the directory. Publish config last, so rollback never rewrites it.
    var config = try index.Lock.acquire(io, fmt(s, "{s}.lock", .{old}), old);
    defer config.deinit(io);
    const data = try sub.change(s, try sub.read(s, old) orelse "", "core.worktree", try sub.relative(s, dest, work));
    try config.file.writeStreamingAll(io, data);
    var file = try index.Lock.acquire(io, fmt(s, "{s}.lock", .{dot}), dot);
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, try marker(s, work, dest));
    try cwd().createDirPath(io, std.fs.path.dirname(dest).?);
    if (display) |p| try s.ctx.err.print("Migrating git directory of '{s}' from\n'{s}' to\n'{s}'\n", .{ p, dot, dest });
    try cwd().renamePreserve(dot, cwd(), dest, io);
    errdefer cwd().renamePreserve(dest, cwd(), dot, io) catch {};
    try cwd().renamePreserve(file.path, cwd(), dot, io);
    file.committed = true;
    errdefer cwd().deleteFile(io, dot) catch {};
    try cwd().rename(fmt(s, "{s}.lock", .{new}), cwd(), new, io);
    config.committed = true;
}

fn empty(s: *State, path: Str) !bool {
    var dir = try cwd().openDir(s.ctx.io, path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(s.ctx.io);
    var it = dir.iterate();
    return try it.next(s.ctx.io) == null;
}

pub fn connect(s: *State, m: Module) !void {
    const work = try s.workPath(m.path);
    const dir = try m.dir(s);
    if (try sub.kind(s, fmt(s, "{s}/HEAD", .{dir})) != .file) return error.InvalidRepository;
    try cwd().createDirPath(s.ctx.io, work);
    var batch = sub.Batch{ .s = s };
    defer batch.deinit();
    const config = try batch.open(fmt(s, "{s}/config", .{dir}));
    config.data = try sub.change(s, config.data, "core.worktree", try sub.relative(s, dir, work));
    const dot = try batch.open(fmt(s, "{s}/.git", .{work}));
    dot.data = try marker(s, work, dir);
    try batch.commit();
}

pub fn clone(s: *State, m: Module, url: Str, o: Options) !void {
    const work = try s.workPath(m.path);
    const dest = try m.dir(s);
    const existing = try sub.kind(s, work) != null;
    if (existing and !try empty(s, work)) return s.fatal("destination path '{s}' already exists and is not an empty directory.", .{work});
    if (try sub.kind(s, dest) != null) {
        if (eq(o.op, "add") and !o.force) return s.fatal("A git directory for '{s}' is found locally; use --force to reactivate it", .{m.name});
        try connect(s, m);
        if (eq(o.op, "add")) try sub.relay(s, try sub.child(s, work, &.{ "checkout", "-q", "-f", "HEAD" }));
        return;
    }
    const failure = "clone of '{s}' into submodule path '{s}' failed";
    if (!o.quiet) try s.ctx.err.print("Cloning into '{s}'...\n", .{work});
    _ = try @import("cmd_transport.zig").localPath(s.ctx, url);
    if (!try sub.fileAllowed(s)) {
        try s.ctx.err.writeAll("fatal: transport 'file' not allowed\n");
        return s.fatal(failure, .{ url, work });
    }
    var args: wt.Names = .empty;
    try args.appendSlice(s.ctx.gpa, &.{ "clone", "-q" });
    const eff_depth: ?u31 = o.depth orelse if (eq(o.op, "update") and m.shallow and (o.recommend_shallow orelse true)) 1 else null;
    if (eff_depth) |d| {
        try args.appendSlice(s.ctx.gpa, &.{ "--depth", fmt(s, "{d}", .{d}) });
    }
    try args.appendSlice(s.ctx.gpa, &.{ "--", url, work });
    const r = try sub.child(s, s.root, args.items);
    try s.ctx.err.writeAll(r.stderr);
    if (!sub.ok(r)) return s.fatal(failure, .{ url, work });
    errdefer cwd().deleteTree(s.ctx.io, work) catch {};
    if (!o.quiet and !starts(url, "file://")) try s.ctx.err.writeAll("done.\n");
    if (try head(s, m.path) == null) return s.fatal("'{s}' does not have a commit checked out", .{m.path});
    if (o.tracking) |b| {
        if (starts(b, "-")) return error.InvalidBranch;
        try sub.relay(s, try sub.child(s, work, &.{ "checkout", "-q", "-B", b, fmt(s, "origin/{s}", .{b}) }));
        const config = fmt(s, "{s}/.git/config", .{work});
        try sub.set(s, config, fmt(s, "branch.{s}.remote", .{b}), "origin");
        try sub.set(s, config, fmt(s, "branch.{s}.merge", .{b}), fmt(s, "refs/heads/{s}", .{b}));
    }
    try absorb(s, m, null);
}

pub fn add(s: *State, modules: sub.Modules, o: Options) !void {
    if (o.args.len == 0 or o.args.len > 2) return error.Usage;
    const url = o.args[0];
    if (!sub.isRelative(url) and !std.fs.path.isAbsolute(url) and std.mem.indexOfScalar(u8, url, ':') == null)
        return s.fatal("repo URL: '{s}' must be absolute or begin with ./|../", .{url});
    if (sub.isRelative(url) and s.prefix.len != 0) return s.fatal("Relative path can only be used from the toplevel of the working tree", .{});
    var stem = std.mem.trimEnd(u8, url, "/");
    if (std.mem.endsWith(u8, stem, ".git")) stem = std.mem.trimEnd(u8, stem[0 .. stem.len - 4], "/");
    const path = std.mem.trimEnd(u8, try s.normalize(if (o.args.len == 2) o.args[1] else std.fs.path.basename(stem)), "/");
    var m = Module{ .path = path, .name = o.name orelse path, .url = url };
    if (!sub.validName(m.name)) return s.fatal("'{s}' is not a valid submodule name", .{m.name});
    try sub.checkPath(s, path);
    if (eq(path, ".gitmodules")) return error.UnsafePath;
    var batch = sub.Batch{ .s = s };
    defer batch.deinit();
    const idx = batch.open(sub.indexPath(s)) catch |e| switch (e) {
        error.PathAlreadyExists => return @import("cmd_index.zig").lockFailed(s, fmt(s, "{s}.lock", .{sub.indexPath(s)})),
        else => return e,
    };
    try sub.loadIndex(s);
    if (s.idx.find(path)) |e| {
        if (!o.force or e.stat.mode != 0o160000) return s.fatal("'{s}' already exists in the index", .{path});
    }
    if (try wt.trackedBelow(s, path)) return s.fatal("'{s}' already exists in the index", .{path});
    for (s.idx.entries.items) |e| if (wt.below(path, e.path)) return s.fatal("'{s}' is in the index", .{e.path});
    if (!o.force) {
        var matcher = try @import("ignore.zig").Matcher.init(s);
        if (try matcher.match(path, true)) |rule| if (!rule.negative) {
            try s.ctx.err.print("The following paths are ignored by one of your .gitignore files:\n{s}\nhint: Use -f if you really want to add them.\nhint: Turn this message off by running\nhint: \"git config advice.addIgnoredFile false\"\n", .{path});
            return error.Refused;
        };
    }
    const file = try batch.open(try s.workPath(".gitmodules"));
    const local = try batch.open(sub.configPath(s));
    for (modules.items.items) |old| {
        if (!eq(old.name, m.name) or eq(old.path, m.path)) continue;
        if (!o.force) return s.fatal("a submodule named '{s}' already exists", .{m.name});
        var i: usize = 1;
        while (true) : (i += 1) {
            const candidate = fmt(s, "{s}{d}", .{ m.name, i });
            for (modules.items.items) |other| {
                if (eq(other.name, candidate)) break;
            } else {
                m.name = candidate;
                break;
            }
        }
        break;
    }
    const resolved = try sub.resolveUrl(s, url, false);
    file.data = try sub.change(s, file.data, m.key(s, "path"), path);
    file.data = try sub.change(s, file.data, m.key(s, "url"), url);
    if (o.tracking) |b| file.data = try sub.change(s, file.data, m.key(s, "branch"), b);
    local.data = try sub.change(s, local.data, m.key(s, "url"), resolved);
    if (!(try sub.matchesActive(s, path) orelse false)) local.data = try sub.change(s, local.data, m.key(s, "active"), "true");
    const work = try s.workPath(path);
    const dest = try m.dir(s);
    const existing = try sub.kind(s, work) != null;
    const fresh = !existing and try sub.kind(s, dest) == null;
    if (existing) {
        if (try sub.kind(s, fmt(s, "{s}/.git", .{work})) == null) return s.fatal("'{s}' already exists and is not a valid git repo", .{path});
        if (try head(s, path) == null) return s.fatal("'{s}' does not have a commit checked out", .{path});
        if (!o.quiet) try s.ctx.out.print("Adding existing repo at '{s}' to the index\n", .{path});
    } else try clone(s, m, resolved, o);
    errdefer if (fresh) {
        cwd().deleteTree(s.ctx.io, work) catch {};
        cwd().deleteTree(s.ctx.io, dest) catch {};
    };
    const id = try head(s, path) orelse return error.MissingHead;
    const blob = try s.repo.writeObject(.blob, file.data);
    try s.idx.put(s.ctx.gpa, .{ .stat = .{ .mode = 0o100644 }, .path = ".gitmodules", .oid = blob });
    try s.idx.put(s.ctx.gpa, .{ .stat = .{ .mode = 0o160000 }, .path = path, .oid = id });
    if (s.idx.version == 0) s.idx.version = try s.initialVersion();
    idx.data = try s.idx.encode(s.ctx.gpa, s.repo.algo);
    try batch.commit();
}

pub fn deinit(s: *State, m: Module, e: index.Entry, display: Str, o: Options) !void {
    const work = try s.workPath(m.path);
    const dot = fmt(s, "{s}/.git", .{work});
    const dir = try m.dir(s);
    const exists = try sub.kind(s, work) != null;
    const populated = exists and !try empty(s, work);
    if (populated) {
        const actual = try head(s, m.path);
        if (!o.force) {
            const staged: bool = blk: {
                const parent = @import("refs.zig").resolve(s.repo, "HEAD", null) catch break :blk true;
                const link = @import("refs.zig").treePath(s.repo, parent, m.path) catch break :blk true;
                break :blk !link.eql(e.oid);
            };
            const dirty = if (actual) |id| blk: {
                const r = try sub.child(s, work, &.{ "status", "--porcelain", "-uall" });
                break :blk !id.eql(e.oid) or !sub.ok(r) or r.stdout.len != 0;
            } else true;
            if (dirty or staged) {
                try s.ctx.err.print("error: the following file has {s}:\n    {s}\n(use --cached to keep the file, or -f to force removal)\n", .{ if (dirty) @as(Str, "local modifications") else "changes staged in the index", m.path });
                return s.fatal("Submodule work tree '{s}' contains local modifications; use '-f' to discard them", .{display});
            }
        }
        if (try sub.kind(s, dot) == .directory) {
            try s.ctx.err.print("warning: Submodule work tree '{s}' contains a .git directory. This will be replaced with a .git file by using absorbgitdirs.\n", .{display});
            try absorb(s, m, display);
        }
    }
    var batch = sub.Batch{ .s = s };
    defer batch.deinit();
    const local = try batch.open(sub.configPath(s));
    local.data = try sub.removeSection(s, local.data, m.section(s));
    const config = fmt(s, "{s}/config", .{dir});
    if (try sub.kind(s, config) != null) {
        const f = try batch.open(config);
        f.data = try sub.change(s, f.data, "core.worktree", null);
        if (eq(f.data, f.original.?)) try s.ctx.err.print("warning: Could not unset core.worktree setting in submodule '{s}'\n", .{display});
    }
    try batch.commit();
    if (exists) {
        try cwd().deleteTree(s.ctx.io, work);
        if (!o.quiet) try s.ctx.out.print("Cleared directory '{s}'\n", .{display});
    }
    try cwd().createDirPath(s.ctx.io, work);
    if (!o.quiet and !eq(local.data, local.original orelse "")) try s.ctx.out.print("Submodule '{s}' ({s}) unregistered for path '{s}'\n", .{ m.name, m.url orelse "", display });
}

// Moving a parent .git directory also relocates its previously absorbed
// children. Repair only a stale link pointing at that exact former location.
pub fn repairMoved(s: *State, m: Module) !void {
    const work = try s.workPath(m.path);
    const dot = fmt(s, "{s}/.git", .{work});
    if (try sub.kind(s, dot) != .file) return;
    const data = try sub.read(s, dot) orelse return;
    const old = fmt(s, "{s}/.git/modules/{s}", .{ s.root, m.name });
    if (!eq(data, try marker(s, work, old))) return;
    try connect(s, m);
}

pub fn embedded(s: *State, path: Str, warning: bool, dry: bool, verbose: bool) !void {
    const oid = try head(s, path) orelse return s.fatal("'{s}/' does not have a commit checked out", .{path});
    if (warning) {
        try s.ctx.err.print("warning: adding embedded git repository: {s}\n", .{path});
        if (@import("cmd_index.zig").enabled(s.cfg.get("advice", "addembeddedrepo"), true)) {
            try s.ctx.err.print("hint: You've added another git repository inside your current repository.\nhint: Clones of the outer repository will not contain the contents of\nhint: the embedded repository and will not know how to obtain it.\nhint: If you meant to add a submodule, use:\nhint: \nhint: \tgit submodule add <url> {s}\nhint: \nhint: If you added this path by mistake, you can remove it from the\nhint: index with:\nhint: \nhint: \tgit rm --cached {s}\nhint: \nhint: See \"git help submodule\" for more information.\n", .{ path, path });
        }
    }
    if (dry or verbose) try s.ctx.out.print("add '{s}'\n", .{path});
    if (!dry) {
        try s.idx.put(s.ctx.gpa, .{ .stat = .{ .mode = 0o160000 }, .path = path, .oid = oid });
        s.dirty = true;
    }
}

// A flattened name still belongs to its original object database. Keep
// only one extra repository open while grep consumes consecutive blobs.
pub const Sources = struct {
    revision: bool = false,
    dirs: std.StringHashMapUnmanaged(Str) = .empty,
    opened: ?@import("repo.zig").Repo = null,
    last: Str = "",

    pub fn deinit(self: *Sources) void {
        if (self.opened) |*r| r.deinit();
        self.opened = null;
    }
    // The print order follows the original gitlink, so x/a can precede
    // x.txt. Restore byte order for Index.find after grep saves its names.
    pub fn prepareLookup(self: *Sources, s: *State) void {
        if (self.dirs.count() == 0) return;
        std.mem.sort(index.Entry, s.idx.entries.items, {}, struct {
            fn less(_: void, a: index.Entry, b: index.Entry) bool {
                if (eq(a.path, b.path)) return a.stage < b.stage;
                return wt.less({}, a.path, b.path);
            }
        }.less);
    }
    pub fn blob(self: *Sources, s: *State, e: *const index.Entry) !Str {
        var parent = std.fs.path.dirname(e.path);
        while (parent) |p| : (parent = std.fs.path.dirname(p)) {
            const dir = self.dirs.get(p) orelse continue;
            if (self.opened == null or !eq(dir, self.last)) {
                self.deinit();
                self.opened = try @import("transport.zig").open(s.ctx, dir);
                self.last = dir;
            }
            return (try self.opened.?.readObject(&e.oid)).data;
        }
        return (try s.repo.readObject(&e.oid)).data;
    }
};

// Flatten only the in-memory view used by ls-files and grep. Keeping the original
// entry metadata lets the normal pathspec, quoting and stage printers run.
pub fn expand(s: *State, sources: ?*Sources) !void {
    try expandAt(s, sources, "", 0);
}

fn expandAt(s: *State, sources: ?*Sources, prefix: Str, depth: usize) anyerror!void {
    if (depth > 64) return error.ExcessiveRecursion;
    s.cfg = try @import("cmd_config.zig").read(s.ctx, s.repo);
    const modules = try sub.Modules.load(s);
    var out: index.Index = .{};
    for (s.idx.entries.items) |e| {
        if (e.stat.mode == 0o160000 and e.stage == 0) {
            if (modules.find(e.path)) |m| {
                if (try m.active(s)) {
                    try sub.checkPath(s, e.path);
                    const work = try s.workPath(e.path);
                    const dir = if (try head(s, e.path) != null) fmt(s, "{s}/.git", .{work}) else try m.dir(s);
                    if (try sub.kind(s, dir) != null) {
                        var nested = try @import("transport.zig").open(s.ctx, dir);
                        defer nested.deinit();
                        var env = try sub.environment(s);
                        var ctx = s.ctx.*;
                        ctx.env = &env;
                        var child = try @import("cmd_index.zig").initState(&ctx, &nested, work);
                        child.root = work;
                        const full = fmt(s, "{s}{s}", .{ prefix, e.path });
                        if (sources) |view| try view.dirs.put(s.ctx.gpa, full, dir);
                        if (sources != null and sources.?.revision) {
                            child.idx = try @import("cmd_checkout.zig").tree(&child, sub.hex(s, e.oid));
                        } else try sub.loadIndex(&child);
                        try expandAt(&child, sources, fmt(s, "{s}/", .{full}), depth + 1);
                        for (child.idx.entries.items) |item| {
                            var entry = item;
                            entry.path = fmt(s, "{s}/{s}", .{ e.path, item.path });
                            try out.entries.append(s.ctx.gpa, entry);
                        }
                        continue;
                    }
                }
            }
        }
        try out.entries.append(s.ctx.gpa, e);
    }
    s.idx = out;
}
