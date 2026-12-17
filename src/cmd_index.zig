const std = @import("std");
const main = @import("main.zig");
const index = @import("index.zig");
const config = @import("config.zig");
const object = @import("object.zig");
const tree = @import("tree.zig");
const Repo = @import("repo.zig").Repo;
const Dir = std.Io.Dir;
const Bytes = []const u8;
const Args = []const [:0]const u8;
const Entry = index.Entry;
const Oid = object.Oid;
fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn starts(s: Bytes, prefix: Bytes) bool {
    return std.mem.startsWith(u8, s, prefix);
}

pub fn enabled(value: ?Bytes, default: bool) bool {
    const v = value orelse return default;
    return !std.ascii.eqlIgnoreCase(v, "false") and !std.ascii.eqlIgnoreCase(v, "no") and !std.ascii.eqlIgnoreCase(v, "off") and v.len != 0 and !eq(v, "0");
}

pub fn run(ctx: *main.Ctx, cmd: Bytes, args: Args) void {
    if (args.len == 1 and eq(args[0], "-h")) {
        ctx.err.print("usage: git {s} [<options>]\n", .{cmd}) catch {};
        ctx.exit(129);
    }
    var repo = ctx.openRepo();
    const code = execute(ctx, &repo, cmd, args) catch |err| switch (err) {
        error.Reported => ctx.exit(128),
        error.Usage => ctx.exit(129),
        error.Corrupt => ctx.die("index file corrupt", .{}),
        error.WriteIndex => ctx.die("Unable to write new index file", .{}),
        else => ctx.die("{s}: {t}", .{ cmd, err }),
    };
    ctx.exit(code);
}

pub const State = struct {
    ctx: *main.Ctx,
    repo: *Repo,
    cfg: config.Config,
    root: Bytes,
    prefix: Bytes,
    idx: index.Index = .{},
    attrs: ?*@import("attr.zig").Store = null,
    dirty: bool = false,
    report_missing_tree: bool = false,
    code: u8 = 0,

    pub fn fatal(s: *State, comptime fmt: Bytes, args: anytype) error{Reported} {
        s.ctx.err.print("fatal: " ++ fmt ++ "\n", args) catch {};
        return error.Reported;
    }

    pub fn usage(s: *State, cmd: Bytes) error{Usage} {
        s.ctx.err.print("usage: git {s} [<options>]\n", .{cmd}) catch {};
        return error.Usage;
    }

    pub fn initialVersion(s: *State) !u32 {
        const env = s.ctx.env.get("GIT_INDEX_VERSION");
        const raw = env orelse s.cfg.get("index", "version") orelse return if (enabled(s.cfg.get("feature", "manyfiles"), false)) 4 else 2;
        const n = std.fmt.parseInt(u32, raw, 10) catch 0;
        if (n >= 2 and n <= 4) return n;
        try s.ctx.err.print("warning: {s} set, but the value is invalid.\nUsing version 3\n", .{if (env != null) "GIT_INDEX_VERSION" else "index.version"});
        return 2;
    }

    pub fn normalize(s: *State, arg: Bytes) !Bytes {
        const abs = try std.fs.path.resolve(s.ctx.gpa, &.{ s.root, s.prefix, arg });
        if (eq(abs, s.root)) return "";
        if (!starts(abs, s.root) or abs[s.root.len] != '/') return s.fatal("'{s}' is outside repository at '{s}'", .{ arg, s.root });
        const path = abs[s.root.len + 1 ..];
        if (std.mem.endsWith(u8, arg, "/")) return std.mem.concat(s.ctx.gpa, u8, &.{ path, "/" });
        return path;
    }

    pub fn workPath(s: *State, path: Bytes) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(s.ctx.gpa, "{s}/{s}", .{ s.root, path }, 0);
    }

    // std.Io.File.Stat lacks dev/uid/gid. Use Linux's no-follow metadata
    // interface so that a symbolic link contributes its own size and times.
    pub fn stat(s: *State, path: Bytes, old: ?*Entry) !?index.Stat {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const abs = try s.workPath(path);
        for (path, 0..) |ch, i| {
            if (ch != '/') continue;
            const parent = Dir.cwd().statFile(s.ctx.io, abs[0 .. s.root.len + 1 + i], .{ .follow_symlinks = false }) catch return null;
            if (parent.kind == .sym_link) return error.BeyondLink;
        }
        if (@import("builtin").os.tag != .linux) {
            const info = Dir.cwd().statFile(s.ctx.io, abs, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return null,
                else => return error.StatFailed,
            };
            // File.Stat has no device or ownership information.
            st = std.mem.zeroes(linux.Statx);
            st.mode = switch (info.kind) {
                .directory => 0o040000,
                .sym_link => 0o120000,
                .file => if (std.Io.File.Permissions.has_executable_bit and info.permissions.toMode() & 0o100 != 0) 0o100755 else 0o100644,
                else => return error.UnsupportedFile,
            };
            st.ino = @bitCast(info.inode);
            st.size = info.size;
            st.mtime.sec = @intCast(@divFloor(info.mtime.nanoseconds, std.time.ns_per_s));
            st.mtime.nsec = @intCast(@mod(info.mtime.nanoseconds, std.time.ns_per_s));
        } else {
            const rc = linux.statx(linux.AT.FDCWD, abs, linux.AT.SYMLINK_NOFOLLOW, .BASIC_STATS, &st);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .NOENT, .NOTDIR => return null,
                else => return error.StatFailed,
            }
        }
        var mode: u32 = switch (st.mode & 0o170000) {
            0o040000 => 0o040000,
            0o100000, 0o120000 => canonical(st.mode),
            else => return error.UnsupportedFile,
        };
        if (old != null and old.?.stat.mode == 0o120000 and st.mode & 0o170000 == 0o100000 and
            !enabled(s.cfg.get("core", "symlinks"), true)) mode = 0o120000;
        if (mode & 0o170000 == 0o100000 and !enabled(s.cfg.get("core", "filemode"), true)) {
            mode = if (old != null and old.?.stat.mode == 0o100755) 0o100755 else 0o100644;
        }
        return .{
            .ctime = @truncate(@as(u64, @bitCast(st.ctime.sec))),
            .ctime_ns = st.ctime.nsec,
            .mtime = @truncate(@as(u64, @bitCast(st.mtime.sec))),
            .mtime_ns = st.mtime.nsec,
            .dev = (st.dev_major << 8) | (st.dev_minor & 255) | ((st.dev_minor & ~@as(u32, 255)) << 12),
            .ino = @truncate(st.ino),
            .mode = mode,
            .uid = st.uid,
            .gid = st.gid,
            .size = @truncate(st.size),
        };
    }

    pub fn content(s: *State, path: Bytes, mode: u32) !Bytes {
        const abs = try s.workPath(path);
        if (mode == 0o120000) {
            const buf = try s.ctx.gpa.alloc(u8, std.fs.max_path_bytes);
            const n = Dir.cwd().readLink(s.ctx.io, abs, buf) catch |err| {
                if (err == error.NotLink and !enabled(s.cfg.get("core", "symlinks"), true))
                    return Dir.cwd().readFileAlloc(s.ctx.io, abs, s.ctx.gpa, .unlimited);
                return err;
            };
            return buf[0..n];
        }
        return Dir.cwd().readFileAlloc(s.ctx.io, abs, s.ctx.gpa, .unlimited);
    }

    pub fn changed(s: *State, e: Entry, st: ?index.Stat) !bool {
        const current = st orelse return true;
        if (e.stat.mode == 0o160000 and current.mode == 0o040000) return false;
        if (current.mode != e.stat.mode or e.flags & index.intent != 0) return true;
        const raw = try s.content(e.path, current.mode);
        const data = try @import("convert.zig").clean(s, e.path, current.mode, raw, .inspect);
        defer s.ctx.gpa.free(data);
        return !object.hash(s.repo.algo, .blob, data).eql(e.oid);
    }
};

fn canonical(mode: u32) u32 {
    return switch (mode & 0o170000) {
        0o120000 => 0o120000,
        0o160000, 0o040000 => 0o160000,
        else => if (mode & 0o100 != 0) 0o100755 else 0o100644,
    };
}

pub fn lockFailed(s: *State, lock_path: Bytes) error{Reported} {
    return s.fatal("Unable to create '{s}': File exists.\n\nAnother git process seems to be running in this repository, e.g.\nan editor opened by 'git commit'. Please make sure all processes\nare terminated then try again. If it still fails, a git process\nmay have crashed in this repository earlier:\nremove the file manually to continue.", .{lock_path});
}

pub fn initState(ctx: *main.Ctx, repo: *Repo, cwd: Bytes) !State {
    const a = ctx.gpa;
    const root = if (ctx.env.get("GIT_WORK_TREE")) |p| try std.fs.path.resolve(a, &.{ cwd, p }) else if (repo.gitfile_root) |r| r else if (eq(std.fs.path.basename(repo.path), ".git")) std.fs.path.dirname(repo.path).? else cwd;
    const prefix = if (cwd.len > root.len and starts(cwd, root) and cwd[root.len] == '/') try std.mem.concat(a, u8, &.{ cwd[root.len + 1 ..], "/" }) else "";
    const cfg = repo.dir.readFileAlloc(ctx.io, "config", a, .unlimited) catch "";
    return .{ .ctx = ctx, .repo = repo, .root = root, .prefix = prefix, .cfg = try config.parse(a, cfg) };
}

fn execute(ctx: *main.Ctx, repo: *Repo, cmd: Bytes, args: Args) !u8 {
    const a = ctx.gpa;
    const cwd = try std.process.currentPathAlloc(ctx.io, a);
    var s = try initState(ctx, repo, cwd);
    if (eq(cmd, "update-index")) s.cfg = try @import("cmd_config.zig").effective(ctx, @import("attr.zig").commonPath(repo));
    const path = if (ctx.env.get("GIT_INDEX_FILE")) |p| try std.fs.path.resolve(a, &.{ cwd, p }) else try std.fs.path.join(a, &.{ repo.path, "index" });
    const lock_path = try std.mem.concat(a, u8, &.{ path, ".lock" });
    var lock: ?index.Lock = null;
    defer if (lock) |*l| l.deinit(ctx.io);
    if (!eq(cmd, "ls-files")) {
        lock = index.Lock.acquire(ctx.io, lock_path, path) catch |err| switch (err) {
            error.PathAlreadyExists => if (eq(cmd, "update-index")) null else return lockFailed(&s, lock_path),
            else => return s.fatal("Unable to create '{s}': {t}", .{ lock_path, err }),
        };
    }
    // A plain read-tree replaces the entire snapshot, even a damaged one.
    const replace = eq(cmd, "read-tree") and for (args) |arg| {
        if (starts(arg, "--prefix")) break false;
    } else true;
    const raw = if (replace) null else Dir.cwd().readFileAlloc(ctx.io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (raw) |data| s.idx = index.Index.decode(a, repo.algo, data, ctx.err) catch |err| switch (err) {
        error.ShortIndex => return s.fatal("{s}: index file smaller than expected", .{ctx.env.get("GIT_INDEX_FILE") orelse ".git/index"}),
        else => return err,
    };
    var result: ?Oid = null;
    if (eq(cmd, "ls-files")) {
        try list(&s, args);
    } else if (eq(cmd, "update-index")) {
        try update(&s, args);
    } else if (eq(cmd, "read-tree")) {
        try readTree(&s, args);
    } else {
        result = try writeTree(&s, args);
    }
    if (s.dirty) {
        // Git defers reporting contention for update-index until a write
        // becomes necessary (read-only options may still succeed).
        if (lock == null) return lockFailed(&s, lock_path);
        for (s.idx.entries.items) |e| {
            if (std.mem.allEqual(u8, e.oid.bytes(), 0)) {
                try ctx.err.print("error: cache entry has null sha1: {s}\n", .{e.path});
                return error.WriteIndex;
            }
        }
        if (s.idx.version == 0) s.idx.version = try s.initialVersion();
        const bytes = try s.idx.encode(a, repo.algo);
        lock.?.commit(ctx.io, bytes) catch return error.WriteIndex;
    }
    if (result) |oid| {
        var hex: [64]u8 = undefined;
        try ctx.out.print("{s}\n", .{oid.hex(&hex)});
    }
    return s.code;
}

const Options = struct {
    add: bool = false,
    remove: bool = false,
    force: bool = false,
    replace: bool = false,
    info: bool = false,
    verbose: bool = false,
    nul: bool = false,
    chmod: ?bool = null,
    mark: u32 = 0,
    set: bool = false,
    quiet: bool = false,
    ignore_missing: bool = false,
};

fn update(s: *State, args: Args) !void {
    var o = Options{};
    var version: ?u32 = null;
    var paths = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (paths or !starts(arg, "-")) {
            try processPath(s, o, try s.normalize(arg));
        } else if (eq(arg, "--")) {
            paths = true;
        } else if (eq(arg, "--add")) {
            o.add = true;
        } else if (eq(arg, "--remove")) {
            o.remove = true;
        } else if (eq(arg, "--force-remove")) {
            o.force = true;
        } else if (eq(arg, "--replace")) {
            o.replace = true;
        } else if (eq(arg, "--info-only")) {
            o.info = true;
        } else if (eq(arg, "--verbose") or eq(arg, "-v")) {
            o.verbose = true;
        } else if (eq(arg, "-z")) {
            o.nul = true;
        } else if (eq(arg, "-q")) {
            o.quiet = true;
        } else if (eq(arg, "--ignore-missing")) {
            o.ignore_missing = true;
        } else if (eq(arg, "--refresh") or eq(arg, "--really-refresh")) {
            try refresh(s, o, eq(arg, "--really-refresh"));
        } else if (eq(arg, "--chmod=+x") or eq(arg, "--chmod=-x")) {
            o.chmod = arg[8] == '+';
        } else if (eq(arg, "--assume-unchanged") or eq(arg, "--no-assume-unchanged") or eq(arg, "--skip-worktree") or eq(arg, "--no-skip-worktree")) {
            o.set = !starts(arg, "--no-");
            o.mark = if (std.mem.endsWith(u8, arg, "worktree")) index.skip else index.assume;
        } else if (eq(arg, "--show-index-version")) {
            try s.ctx.out.print("{d}\n", .{s.idx.version});
        } else if (eq(arg, "--index-version") or starts(arg, "--index-version=")) {
            const v = if (arg.len > 15) arg[16..] else blk: {
                i += 1;
                if (i == args.len) return s.usage("update-index");
                break :blk args[i];
            };
            version = std.fmt.parseInt(u32, v, 10) catch return s.usage("update-index");
            if (version.? < 2 or version.? > 4) return s.fatal("index-version {d} not in range: 2..4", .{version.?});
        } else if (eq(arg, "--cacheinfo")) {
            i += 1;
            if (i == args.len) return badCache(s);
            var fields = std.mem.splitScalar(u8, args[i], ',');
            const mode = fields.next().?;
            if (fields.next()) |oid| {
                if (fields.peek() == null) return badCache(s);
                try cacheInfo(s, o, mode, oid, fields.rest(), true);
            } else {
                if (i + 2 >= args.len) return badCache(s);
                try cacheInfo(s, o, mode, args[i + 1], args[i + 2], false);
                i += 2;
            }
        } else if (eq(arg, "--index-info") or eq(arg, "--stdin")) {
            if (i + 1 != args.len) return s.usage("update-index");
            try stdinPaths(s, o, eq(arg, "--index-info"));
        } else return s.usage("update-index");
    }
    if (version) |v| {
        if (o.verbose) try s.ctx.out.print("index-version: was {d}, set to {d}\n", .{ s.idx.version, v });
        s.dirty = s.dirty or v != s.idx.version;
        s.idx.version = v;
    }
}

fn badCache(s: *State) error{Usage} {
    s.ctx.err.writeAll("error: option 'cacheinfo' expects <mode>,<sha1>,<path>\n") catch {};
    return error.Usage;
}

fn cacheInfo(s: *State, o: Options, raw: Bytes, hex: Bytes, path: Bytes, comma: bool) !void {
    const mode = std.fmt.parseInt(u32, raw, 8) catch return badCache(s);
    const oid = Oid.parseHex(s.repo.algo, hex) catch return if (comma) badCache(s) else s.fatal("git update-index: --cacheinfo cannot add {s}", .{hex});
    if (!try install(s, o, .{ .path = path, .oid = oid, .stat = .{ .mode = canonical(mode) } }))
        return s.fatal("git update-index: --cacheinfo cannot add {s}", .{path});
    if (o.verbose) try s.ctx.out.print("add '{s}'\n", .{path});
}

fn conflict(s: *State, path: Bytes, stage: u2) !?Bytes {
    for (path, 0..) |ch, i| {
        if (ch == '/') {
            if (s.idx.find(path[0..i])) |e| if (e.stage == stage) return e.path;
        }
    }
    const dir = try std.mem.concat(s.ctx.gpa, u8, &.{ path, "/" });
    for (s.idx.entries.items[s.idx.lower(dir)..]) |e| {
        if (!starts(e.path, dir)) break;
        if (e.stage == stage) return e.path;
    }
    return null;
}

pub fn install(s: *State, o: Options, e: Entry) !bool {
    if (!index.validPath(e.path, e.stat.mode)) {
        try s.ctx.err.print("error: Invalid path '{s}'\n", .{e.path});
        return false;
    }
    var allow = o.add or s.idx.find(e.path) != null;
    if (allow) {
        while (try conflict(s, e.path, e.stage)) |other| {
            if (!o.replace) {
                try s.ctx.err.print("error: '{s}' appears as both a file and as a directory\n", .{e.path});
                allow = false;
                break;
            }
            _ = s.idx.remove(other);
        }
    }
    if (!allow) {
        try s.ctx.err.print("error: {s}: cannot add to the index - missing --add option?\n", .{e.path});
        return false;
    }
    try s.idx.put(s.ctx.gpa, e);
    s.dirty = true;
    return true;
}

pub fn processPath(s: *State, o: Options, path: Bytes) !void {
    if (!index.validPath(path, 0)) {
        try s.ctx.err.print("Ignoring path {s}\n", .{path});
        return;
    }
    const old = s.idx.find(path);
    if (o.mark != 0) {
        if (old == null or old.?.stage != 0) return s.fatal("Unable to mark file {s}", .{path});
        if (o.set) old.?.flags |= o.mark else old.?.flags &= ~o.mark;
        s.idx.invalidate(path);
        s.dirty = true;
        return;
    }
    if (o.force) {
        s.dirty = s.idx.remove(path) or s.dirty;
        if (o.verbose) try s.ctx.out.print("remove '{s}'\n", .{path});
        return;
    }
    if (old != null and old.?.flags & index.skip != 0) {
        if (o.remove) s.dirty = s.idx.remove(path) or s.dirty;
    } else {
        const st = s.stat(path, old) catch |err| {
            switch (err) {
                error.BeyondLink => try s.ctx.err.print("error: '{s}' is beyond a symbolic link\n", .{path}),
                error.UnsupportedFile => try s.ctx.err.print("error: {s}: unsupported file type\n", .{path}),
                else => return err,
            }
            return s.fatal("Unable to process path {s}", .{path});
        };
        if (st == null or st.?.mode == 0o040000) {
            if (o.remove and (st == null or old != null)) {
                s.dirty = s.idx.remove(path) or s.dirty;
            } else {
                try s.ctx.err.print("error: {s}: {s}\n", .{ path, if (st == null) "does not exist and --remove not passed" else "is a directory - add files inside instead" });
                return s.fatal("Unable to process path {s}", .{path});
            }
        } else if (old == null or old.?.flags & index.assume == 0) {
            const raw = try s.content(path, st.?.mode);
            const data = try @import("convert.zig").clean(s, path, st.?.mode, raw, if (o.info) .inspect else .write);
            const oid = if (o.info) object.hash(s.repo.algo, .blob, data) else try s.repo.writeObject(.blob, data);
            if (!try install(s, o, .{ .path = path, .oid = oid, .stat = st.? })) return s.fatal("Unable to process path {s}", .{path});
        }
    }
    if (o.verbose) try s.ctx.out.print("add '{s}'\n", .{path});
    if (o.chmod) |plus| {
        const e = s.idx.find(path) orelse return s.fatal("Unable to chmod {s}", .{path});
        if (e.stat.mode & 0o170000 != 0o100000) return s.fatal("Unable to chmod {s}", .{path});
        e.stat.mode = if (plus) 0o100755 else 0o100644;
        s.idx.invalidate(path);
        s.dirty = true;
        if (o.verbose) try s.ctx.out.print("chmod {s}x '{s}'\n", .{ if (plus) "+" else "-", path });
    }
}

fn refresh(s: *State, o: Options, really: bool) !void {
    var previous: Bytes = "";
    for (s.idx.entries.items) |*e| {
        if (eq(e.path, previous)) continue;
        previous = e.path;
        if (e.flags & index.skip != 0 or (!really and e.flags & index.assume != 0)) continue;
        if (e.stage == 0) {
            const st = s.stat(e.path, e) catch null;
            if (st == null and o.ignore_missing) continue;
            if (!try s.changed(e.*, st)) {
                if (!std.meta.eql(st.?, e.stat) and e.stat.mode != 0o160000) {
                    e.stat = st.?;
                    s.dirty = true;
                }
                continue;
            }
            if (really and st != null and e.flags & index.assume != 0) {
                e.flags &= ~index.assume;
                s.dirty = true;
            }
        }
        if (!o.quiet) {
            try s.ctx.out.print("{s}: needs {s}\n", .{ e.path, if (e.stage != 0) "merge" else "update" });
            s.code = 1;
        }
    }
}

test {
    _ = index;
}

const escapes = "\x07\x08\t\n\x0b\x0c\r\"\\";
const letters = "abtnvfr\"\\";

pub fn unquote(a: std.mem.Allocator, path: Bytes) !Bytes {
    if (!starts(path, "\"")) return path;
    if (path.len < 2 or path[path.len - 1] != '"') return error.Malformed;
    var out = std.Io.Writer.Allocating.init(a);
    var i: usize = 1;
    while (i < path.len - 1) : (i += 1) {
        if (path[i] != '\\') {
            try out.writer.writeByte(path[i]);
            continue;
        }
        i += 1;
        if (std.mem.indexOfScalar(u8, letters, path[i])) |n| {
            try out.writer.writeByte(escapes[n]);
        } else {
            if (i + 3 >= path.len) return error.Malformed;
            try out.writer.writeByte(try std.fmt.parseInt(u8, path[i .. i + 3], 8));
            i += 2;
        }
    }
    return out.written();
}

fn stdinPaths(s: *State, o: Options, info: bool) !void {
    var buf: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(s.ctx.io, &buf);
    const data = try reader.interface.allocRemaining(s.ctx.gpa, .unlimited);
    var lines = std.mem.splitScalar(u8, data, if (o.nul) 0 else '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.peek() == null) break;
        var path = line;
        var mode: u32 = 0;
        var stage: u2 = 0;
        var oid: Oid = undefined;
        if (info) {
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return s.fatal("malformed index info {s}", .{line});
            path = line[tab + 1 ..];
            var parts = std.mem.tokenizeScalar(u8, line[0..tab], ' ');
            mode = std.fmt.parseInt(u32, parts.next() orelse "", 8) catch return s.fatal("malformed index info {s}", .{line});
            var hex = parts.next() orelse "";
            if (object.Kind.parse(hex) != null) hex = parts.next() orelse "";
            oid = Oid.parseHex(s.repo.algo, hex) catch return s.fatal("malformed index info {s}", .{line});
            if (parts.next()) |n| stage = std.fmt.parseInt(u2, n, 10) catch return s.fatal("malformed index info {s}", .{line});
            if (parts.next() != null) return s.fatal("malformed index info {s}", .{line});
        }
        if (!o.nul) path = unquote(s.ctx.gpa, path) catch return s.fatal("malformed index info {s}", .{line});
        if (!info) {
            try processPath(s, o, try s.normalize(path));
        } else if (!index.validPath(path, mode)) {
            try s.ctx.err.print("Ignoring path {s}\n", .{path});
        } else if (mode == 0) {
            s.dirty = s.idx.remove(path) or s.dirty;
        } else if (!try install(s, .{ .add = true, .replace = true }, .{ .path = path, .oid = oid, .stage = stage, .stat = .{ .mode = canonical(mode) } })) {
            return s.fatal("git update-index: unable to update {s}", .{path});
        }
    }
}

pub fn quoted(w: *std.Io.Writer, path: Bytes, high: bool) !void {
    const limit: u8 = if (high) 127 else 255;
    for (path) |c| {
        if (c < 32 or c == 127 or c > limit or c == '"' or c == '\\') break;
    } else return w.writeAll(path);
    try w.writeByte('"');
    for (path) |c| {
        if (std.mem.indexOfScalar(u8, escapes, c)) |i| {
            try w.writeByte('\\');
            try w.writeByte(letters[i]);
        } else if (c < 32 or c == 127 or c > limit) {
            try w.print("\\{o:0>3}", .{c});
        } else try w.writeByte(c);
    }
    try w.writeByte('"');
}

const Listing = struct {
    cached: bool = false,
    stage: bool = false,
    unmerged: bool = false,
    modified: bool = false,
    deleted: bool = false,
    others: bool = false,
    nul: bool = false,
    debug: bool = false,
    tag: bool = false,
    lower: bool = false,
    full: bool = false,
    globs: @import("plumbing.zig").Globs = .{},

    fn show(l: Listing, s: *State, path: Bytes, entry: ?Entry, tag: u8) !void {
        const w = s.ctx.out;
        if (l.tag) try w.print("{c} ", .{if (l.lower and entry != null and entry.?.flags & index.assume != 0) std.ascii.toLower(tag) else tag});
        if (l.stage and entry != null) {
            const e = entry.?;
            var hex: [64]u8 = undefined;
            try w.print("{o:0>6} {s} {d}\t", .{ e.stat.mode, e.oid.hex(&hex), e.stage });
        }
        const name = if (l.full) path else if (starts(path, s.prefix)) path[s.prefix.len..] else try std.fs.path.relativePosix(s.ctx.gpa, s.root, s.prefix, path);
        if (l.nul) try w.writeAll(name) else try quoted(w, name, enabled(s.cfg.get("core", "quotepath"), true));
        try w.writeByte(if (l.nul) 0 else '\n');
        if (l.debug and entry != null) {
            const st = entry.?.stat;
            try w.print("  ctime: {d}:{d}\n  mtime: {d}:{d}\n  dev: {d}\tino: {d}\n  uid: {d}\tgid: {d}\n  size: {d}\tflags: {x}\n", .{ st.ctime, st.ctime_ns, st.mtime, st.mtime_ns, st.dev, st.ino, st.uid, st.gid, st.size, entry.?.debugFlags() });
        }
    }
};

fn list(s: *State, args: Args) !void {
    var l = Listing{};
    var recurse = false;
    var error_unmatch = false;
    var paths = false;
    for (args) |arg| {
        if (paths or !starts(arg, "-")) {
            try l.globs.add(s, arg);
        } else if (eq(arg, "--")) {
            paths = true;
        } else if (eq(arg, "--recurse-submodules")) {
            recurse = true;
        } else if (eq(arg, "--error-unmatch")) {
            error_unmatch = true;
        } else if (eq(arg, "--cached")) {
            l.cached = true;
        } else if (eq(arg, "--stage")) {
            l.stage = true;
        } else if (eq(arg, "--unmerged")) {
            l.unmerged = true;
        } else if (eq(arg, "--deleted")) {
            l.deleted = true;
        } else if (eq(arg, "--modified")) {
            l.modified = true;
        } else if (eq(arg, "--others")) {
            l.others = true;
        } else if (eq(arg, "--debug")) {
            l.debug = true;
        } else if (eq(arg, "--full-name")) {
            l.full = true;
        } else for (arg[1..]) |ch| switch (ch) {
            'c' => l.cached = true,
            's' => l.stage = true,
            'u' => l.unmerged = true,
            'd' => l.deleted = true,
            'm' => l.modified = true,
            'o' => l.others = true,
            'z' => l.nul = true,
            't' => l.tag = true,
            'v' => {
                l.tag = true;
                l.lower = true;
            },
            else => return s.usage("ls-files"),
        };
    }
    if (recurse) {
        if (l.deleted or l.modified or l.others or l.unmerged) return s.fatal("ls-files --recurse-submodules unsupported mode", .{});
        try @import("sub_store.zig").expand(s, null);
    }
    try l.globs.prepare(s, error_unmatch);
    l.stage = l.stage or l.unmerged;
    l.cached = l.cached or l.stage or !(l.deleted or l.modified or l.others);
    if (l.others) {
        var names: std.ArrayList(Bytes) = .empty;
        try others(s, l, "", &names);
        std.mem.sort(Bytes, names.items, {}, struct {
            fn less(_: void, a: Bytes, b: Bytes) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        for (names.items) |path| try l.show(s, path, null, '?');
    }
    for (s.idx.entries.items) |*e| {
        if (!try l.globs.matches(e.path) or (l.unmerged and e.stage == 0)) continue;
        if (l.cached) try l.show(s, e.path, e.*, if (e.stage != 0) 'M' else if (e.flags & index.skip != 0) 'S' else 'H');
        if (!(l.deleted or l.modified) or e.flags & index.skip != 0) continue;
        const st = s.stat(e.path, e) catch null;
        if (l.deleted and st == null) try l.show(s, e.path, e.*, 'R');
        if (l.modified and (st == null or e.flags & index.assume == 0) and try s.changed(e.*, st)) try l.show(s, e.path, e.*, 'C');
    }
}

pub fn others(s: *State, l: Listing, prefix: Bytes, names: *std.ArrayList(Bytes)) anyerror!void {
    const a = s.ctx.gpa;
    const io = s.ctx.io;
    var dir = try Dir.cwd().openDir(io, try s.workPath(prefix), .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |item| {
        if (eq(item.name, ".git")) continue;
        const path = try std.mem.concat(a, u8, &.{ prefix, item.name });
        if (s.idx.find(path) != null) continue;
        if (item.kind == .directory) {
            try others(s, l, try std.mem.concat(a, u8, &.{ path, "/" }), names);
        } else if (try l.globs.matches(path)) try names.append(a, path);
    }
}

const BuildMode = enum { write, missing_ok, prime };
const Built = struct { oid: Oid, cache: index.Cache, empty: bool };

/// Entries under a directory form a contiguous range in index order. The
/// serialized tree is ordered by tree.build, the cache children by length.
/// Priming a cache during read-tree must never create new tree objects.
fn buildTree(s: *State, entries: []const Entry, prefix: Bytes, name: Bytes, mode: BuildMode, depth: usize) anyerror!Built {
    if (depth > 1024) return error.TooDeep;
    const a = s.ctx.gpa;
    var items: std.ArrayList(tree.Entry) = .empty;
    var cache = index.Cache{ .name = name };
    var valid = true;
    var i: usize = 0;
    while (i < entries.len) {
        const e = entries[i];
        const rest = e.path[prefix.len..];
        i += 1;
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
            const dir = e.path[0 .. prefix.len + slash + 1];
            const start = i - 1;
            while (i < entries.len and starts(entries[i].path, dir)) i += 1;
            const sub = try buildTree(s, entries[start..i], dir, rest[0..slash], mode, depth + 1);
            if (sub.cache.oid == null) valid = false;
            try cache.children.append(a, sub.cache);
            if (!sub.empty) try items.append(a, .{ .mode = 0o040000, .name = sub.cache.name, .oid = sub.oid });
        } else if (e.flags & index.intent != 0) {
            valid = false;
        } else {
            if (mode == .write and e.stat.mode != 0o160000 and !s.repo.hasObject(&e.oid)) {
                var hex: [64]u8 = undefined;
                try s.ctx.err.print("error: invalid object {o} {s} for '{s}'\n", .{ e.stat.mode, e.oid.hex(&hex), e.path });
                return s.fatal("git-write-tree: error building trees", .{});
            }
            try items.append(a, .{ .mode = e.stat.mode, .name = rest, .oid = e.oid });
        }
    }
    cache.sort();
    const bytes = try tree.build(a, items.items);
    const oid = if (mode == .prime) object.hash(s.repo.algo, .tree, bytes) else try s.repo.writeObject(.tree, bytes);
    if (valid and (mode != .prime or bytes.len == 0 or s.repo.hasObject(&oid))) {
        cache.oid = oid;
        cache.count = @intCast(entries.len);
    }
    return .{ .oid = oid, .cache = cache, .empty = items.items.len == 0 };
}

pub fn writeTree(s: *State, args: Args) !Oid {
    var prefix: Bytes = "";
    var mode: BuildMode = .write;
    for (args) |arg| {
        if (eq(arg, "--missing-ok")) {
            mode = .missing_ok;
        } else if (starts(arg, "--prefix=")) {
            prefix = arg["--prefix=".len..];
        } else return s.usage("write-tree");
    }
    var unmerged = false;
    for (s.idx.entries.items) |e| {
        if (e.stage != 0) {
            var hex: [64]u8 = undefined;
            try s.ctx.err.print("{s}: unmerged ({s})\n", .{ e.path, e.oid.hex(&hex) });
            unmerged = true;
        }
    }
    if (unmerged) return s.fatal("git-write-tree: error building trees", .{});
    var root: ?Oid = null;
    if (s.idx.cache) |cache| {
        if (cache.oid) |oid| {
            if (cache.count == s.idx.entries.items.len and (cache.count == 0 or s.repo.hasObject(&oid))) root = oid;
        }
    }
    if (root == null) {
        const built = try buildTree(s, s.idx.entries.items, "", "", mode, 0);
        s.idx.cache = built.cache;
        root = built.oid;
        s.dirty = true;
    }
    var node = &s.idx.cache.?;
    var parts = std.mem.tokenizeScalar(u8, prefix, '/');
    while (parts.next()) |part| {
        node = node.child(part) orelse return s.fatal("git-write-tree: prefix {s} not found", .{prefix});
    }
    return if (node == &s.idx.cache.?) root.? else node.oid orelse s.fatal("git-write-tree: prefix {s} not found", .{prefix});
}

/// Peel through loose tag/commit headers without accepting revision syntax.
/// Errors unwind the lock before the CLI reports failure.
pub fn treeObject(repo: *Repo, start: Oid) !Bytes {
    var oid = start;
    for (0..64) |_| {
        if (oid.eql(object.hash(repo.algo, .tree, ""))) return "";
        const obj = try repo.readObject(&oid);
        const key: Bytes = switch (obj.kind) {
            .tree => return obj.data,
            .tag => "object ",
            .commit => "tree ",
            .blob => return error.NotTree,
        };
        if (!starts(obj.data, key) or obj.data.len < key.len + repo.algo.hexLen()) return error.NotTree;
        oid = try Oid.parseHex(repo.algo, obj.data[key.len..][0..repo.algo.hexLen()]);
    }
    return error.NotTree;
}

pub fn unpack(s: *State, data: Bytes, prefix: Bytes, depth: usize) anyerror!void {
    if (depth > 1024) return error.TooDeep;
    var it = tree.iterate(s.repo.algo, data);
    while (try it.next()) |e| {
        const path = try std.mem.concat(s.ctx.gpa, u8, &.{ prefix, e.name });
        if (!index.validPath(path, e.mode) or std.mem.indexOfScalar(u8, e.name, '/') != null) {
            try s.ctx.err.print("error: invalid path '{s}'\n", .{path});
            return error.Reported;
        }
        if (e.isTree()) {
            const sub = s.repo.readObject(&e.oid) catch |err| {
                if (s.report_missing_tree and err == error.MissingObject) {
                    var buf: [64]u8 = undefined;
                    return s.fatal("unable to read tree {s}", .{e.oid.hex(&buf)});
                }
                return err;
            };
            if (sub.kind != .tree) return error.NotTree;
            try unpack(s, sub.data, try std.mem.concat(s.ctx.gpa, u8, &.{ path, "/" }), depth + 1);
        } else {
            const overlap = if (s.idx.find(path) != null) path else try conflict(s, path, 0);
            if (overlap) |other| {
                try s.ctx.err.print("error: Entry '{s}' overlaps with '{s}'.  Cannot bind.\n", .{ other, path });
                return error.Reported;
            }
            try s.idx.put(s.ctx.gpa, .{ .path = path, .oid = e.oid, .stat = .{ .mode = canonical(e.mode) } });
        }
    }
}

fn readTree(s: *State, args: Args) !void {
    var dry = false;
    var empty = false;
    var prefix: Bytes = "";
    var name: ?Bytes = null;
    for (args) |arg| {
        if (eq(arg, "-n") or eq(arg, "--dry-run")) {
            dry = true;
        } else if (eq(arg, "--empty")) {
            empty = true;
        } else if (starts(arg, "--prefix=")) {
            prefix = arg["--prefix=".len..];
            if (starts(prefix, "/")) return s.fatal("Invalid prefix, prefix cannot start with '/'", .{});
            if (prefix.len != 0 and prefix[prefix.len - 1] != '/') prefix = try std.mem.concat(s.ctx.gpa, u8, &.{ prefix, "/" });
        } else if (starts(arg, "-") or name != null) {
            return s.usage("read-tree");
        } else name = arg;
    }
    if (empty and name != null) return s.fatal("passing trees as arguments contradicts --empty", .{});
    if (name == null and !empty) try s.ctx.err.writeAll("warning: read-tree: emptying the index with no arguments is deprecated; use --empty\n");
    if (prefix.len == 0) s.idx = .{};
    if (name) |n| {
        const oid = @import("refs.zig").resolve(s.repo, n, s.ctx.err) catch return s.fatal("Not a valid object name {s}", .{n});
        const data = treeObject(s.repo, oid) catch return s.fatal("failed to unpack tree object {s}", .{n});
        try unpack(s, data, prefix, 0);
    }
    s.idx.cache = (try buildTree(s, s.idx.entries.items, "", "", .prime, 0)).cache;
    s.dirty = !dry;
}
