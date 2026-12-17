const packed_store = @import("pack_store.zig");
const std = @import("std");
const object = @import("object.zig");
const worktree = @import("refs_worktree.zig");
const config = @import("config.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Oid = object.Oid;

/// POSIX mode bits as permissions; Windows has no mode, so files keep their defaults.
pub fn permissionsFromMode(mode: u32) Io.File.Permissions {
    return if (@import("builtin").os.tag == .windows) .default_file else .fromMode(@intCast(mode));
}
/// The POSIX mode of `p`; Windows reports a plain regular-file mode.
pub fn modeOf(p: Io.File.Permissions) u32 {
    return if (@import("builtin").os.tag == .windows) 0o644 else p.toMode();
}

pub const Repo = struct {
    // Zig 0.16 setReadOnly references a missing Windows constant.
    pub const object_permissions: Io.File.Permissions = if (@import("builtin").os.tag == .windows) @enumFromInt(1) else .fromMode(0o444);
    io: Io,
    gpa: Allocator,
    /// Absolute path of the git directory, without trailing slash.
    path: []const u8,
    dir: Dir,
    algo: object.Algo,
    /// Directory that held the `.git` file, when the repository was found through one.
    gitfile_root: ?[]const u8 = null,

    pack_cache: *packed_store.Cache,
    replacements: @import("export_replace.zig").Map = .empty,
    common: ?worktree.Common = null,

    pub fn commonDir(repo: *const Repo) Dir {
        return if (repo.common) |c| c.dir else repo.dir;
    }

    pub fn deinit(repo: *Repo) void {
        repo.replacements.deinit(repo.gpa);
        repo.pack_cache.bases.clear();
        repo.pack_cache.idx.arena.deinit();
        repo.pack_cache.midx.arena.deinit();
        repo.gpa.destroy(repo.pack_cache);
        if (repo.common) |c| c.close(repo.io, repo.gpa);
        repo.dir.close(repo.io);
        repo.gpa.free(repo.path);
        if (repo.gitfile_root) |p| repo.gpa.free(p);
    }

    pub fn objectPath(_: *const Repo, oid: *const Oid, buf: *[80]u8) []const u8 {
        var hex_buf: [64]u8 = undefined;
        const hex = oid.hex(&hex_buf);
        return std.fmt.bufPrint(buf, "objects/{s}/{s}", .{ hex[0..2], hex[2..] }) catch unreachable;
    }

    pub fn hasObject(repo: *const Repo, oid: *const Oid) bool {
        var buf: [80]u8 = undefined;
        repo.commonDir().access(repo.io, repo.objectPath(oid, &buf), .{}) catch {
            const obj = packed_store.read(repo, oid) catch return false;
            obj.deinit(repo.gpa);
        };
        return true;
    }

    /// Writes the object unless it already exists; never rewrites an existing file.
    pub fn writeObject(repo: *const Repo, kind: object.Kind, payload: []const u8) !Oid {
        var buf: [object.max_header_len]u8 = undefined;
        return repo.writeWithHeader(object.header(&buf, kind, payload.len), payload);
    }

    pub fn writeWithHeader(repo: *const Repo, hdr: []const u8, payload: []const u8) !Oid {
        const oid = object.hashWithHeader(repo.algo, hdr, payload);
        if (repo.hasObject(&oid)) return oid;
        const z = try object.deflateWithHeader(repo.gpa, hdr, payload);
        defer repo.gpa.free(z);

        var buf: [80]u8 = undefined;
        const path = repo.objectPath(&oid, &buf);
        // Like git's finalize_object_file: publish with a hard link (never replaces an object
        // that appeared meanwhile); if linking fails for any other reason (EXDEV, EPERM, file
        // systems without hard links, ...), fall back to rename.
        repo.writeFileOnce(path, z, .link) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => try repo.writeFileOnce(path, z, .rename),
        };
        return oid;
    }

    /// Writes `bytes` to a temporary file (mode 0444) and publishes it at `path`. Nothing is
    /// left behind on failure: the temporary file is unnamed (link) or deleted (rename).
    fn writeFileOnce(repo: *const Repo, path: []const u8, bytes: []const u8, how: enum { link, rename }) !void {
        var af = try repo.commonDir().createFileAtomic(repo.io, path, .{
            .permissions = Repo.object_permissions,
            .make_path = true,
            .replace = how == .rename,
        });
        defer af.deinit(repo.io);
        var w = af.file.writer(repo.io, &.{});
        try w.interface.writeAll(bytes);
        try w.interface.flush();
        switch (how) {
            .link => try af.link(repo.io),
            .rename => try af.replace(repo.io),
        }
    }

    pub const ReadError = object.DecodeError || error{
        MissingObject,
        HashMismatch,
        ReadFailed,
    };

    fn readCompressed(repo: *const Repo, oid: *const Oid) ReadError![]u8 {
        var buf: [80]u8 = undefined;
        return repo.commonDir().readFileAlloc(repo.io, repo.objectPath(oid, &buf), repo.gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => error.MissingObject,
            error.OutOfMemory => error.OutOfMemory,
            else => error.ReadFailed,
        };
    }

    /// Type and size only, inflating just the header (git's `cat-file -t/-s`).
    pub fn readHeader(repo: *const Repo, input: *const Oid) ReadError!object.Header {
        const actual = try @import("export_replace.zig").resolve(repo, input.*);
        const oid = &actual;
        const z = repo.readCompressed(oid) catch |e| {
            if (e != error.MissingObject) return e;
            const obj = try packed_store.read(repo, oid);
            defer obj.deinit(repo.gpa);
            return .{ .kind = obj.kind, .size = obj.data.len };
        };
        defer repo.gpa.free(z);
        return object.inflateHeader(repo.gpa, z);
    }

    /// Reads, inflates and checks the content against the object's name. Caller owns `data`.
    pub fn readObject(repo: *const Repo, input: *const Oid) ReadError!object.Object {
        const actual = try @import("export_replace.zig").resolve(repo, input.*);
        const oid = &actual;
        const z = repo.readCompressed(oid) catch |e| return if (e == error.MissingObject) packed_store.read(repo, oid) else e;
        defer repo.gpa.free(z);
        const obj = try object.inflate(repo.gpa, z);
        if (!object.hash(repo.algo, obj.kind, obj.data).eql(oid.*)) {
            obj.deinit(repo.gpa);
            return error.HashMismatch;
        }
        return obj;
    }

    pub const ResolveError = error{ NotFound, Ambiguous, OutOfMemory };

    /// Full hex names resolve without checking existence, as in git; shorter
    /// prefixes of 4+ digits must match exactly one distinct object. Hex case is ignored.
    pub fn resolve(repo: *const Repo, raw_name: []const u8) ResolveError!Oid {
        if (raw_name.len < 4 or raw_name.len > repo.algo.hexLen()) return error.NotFound;
        var name_buf: [64]u8 = undefined;
        const name = std.ascii.lowerString(&name_buf, raw_name);
        if (Oid.parseHex(repo.algo, name)) |oid| return oid else |_| {}
        for (name) |c| if (!object.isLowerHex(c)) return error.NotFound;

        var found: ?Oid = null;
        _ = packed_store.lookup(repo, null, name, &found) catch |e| return if (e == error.Ambiguous) error.Ambiguous else error.OutOfMemory;
        var sub_buf: [16]u8 = undefined;
        const sub = std.fmt.bufPrint(&sub_buf, "objects/{s}", .{name[0..2]}) catch unreachable;
        var dir = repo.commonDir().openDir(repo.io, sub, .{ .iterate = true }) catch return found orelse error.NotFound;
        defer dir.close(repo.io);

        var it = dir.iterate();
        while (it.next(repo.io) catch return error.NotFound) |entry| {
            if (entry.kind != .file) continue;
            if (entry.name.len != repo.algo.hexLen() - 2) continue;
            if (!std.mem.startsWith(u8, entry.name, name[2..])) continue;
            var full: [64]u8 = undefined;
            @memcpy(full[0..2], name[0..2]);
            @memcpy(full[2..][0..entry.name.len], entry.name);
            const oid = Oid.parseHex(repo.algo, full[0..repo.algo.hexLen()]) catch continue;
            if (found) |old| if (!old.eql(oid)) return error.Ambiguous;
            found = oid;
        }
        return found orelse error.NotFound;
    }
};

pub const OpenError = error{
    NotARepository,
    UnsupportedVersion,
    BadConfig,
    UnknownExtension,
    UnknownObjectFormat,
    OutOfMemory,
};

pub const OpenFailure = struct {
    detail: []const u8 = "",
};

/// Finds the git directory from $GIT_DIR or by walking up from the cwd.
pub fn open(io: Io, gpa: Allocator, env: *const std.process.Environ.Map, failure: *OpenFailure) OpenError!Repo {
    const cwd = std.process.currentPathAlloc(io, gpa) catch return error.NotARepository;
    defer gpa.free(cwd);

    var gitfile_root: ?[]const u8 = null;
    errdefer if (gitfile_root) |p| gpa.free(p);
    const git_dir = if (env.get("GIT_DIR")) |d| blk: {
        const absolute = try std.fs.path.resolve(gpa, &.{ cwd, d });
        if (try readGitfile(io, gpa, std.fs.path.dirname(absolute) orelse "/", absolute)) |target| {
            gpa.free(absolute);
            break :blk target;
        }
        break :blk absolute;
    } else try discoverFrom(io, gpa, cwd, env.get("GIT_CEILING_DIRECTORIES"), &gitfile_root, env.get("GIT_DISCOVERY_ACROSS_FILESYSTEM"));
    errdefer gpa.free(git_dir);

    var dir = Dir.openDirAbsolute(io, git_dir, .{}) catch return error.NotARepository;
    errdefer dir.close(io);
    dir.access(io, "HEAD", .{}) catch return error.NotARepository;
    const common = if (env.get("GIT_COMMON_DIR")) |d| blk: {
        const base = try std.fs.path.resolve(gpa, &.{ cwd, d });
        errdefer gpa.free(base);
        break :blk worktree.Common{ .path = base, .dir = Dir.openDirAbsolute(io, base, .{}) catch return error.NotARepository };
    } else try worktree.openCommon(io, gpa, dir, git_dir);
    errdefer if (common) |c| c.close(io, gpa);
    const shared = if (common) |c| c.dir else dir;
    if (!hasStore(io, shared)) return error.NotARepository;

    const cache = try gpa.create(packed_store.Cache);
    errdefer gpa.destroy(cache);
    cache.* = .{};
    const algo = try readFormat(io, gpa, shared, failure, cache);
    var r: Repo = .{ .pack_cache = cache, .io = io, .gpa = gpa, .path = git_dir, .dir = dir, .algo = algo, .gitfile_root = gitfile_root, .common = common };
    @import("export_replace.zig").load(&r, env) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    return r;
}

pub fn discover(io: Io, gpa: Allocator, cwd: []const u8, ceilings: ?[]const u8) OpenError![]const u8 {
    var root: ?[]const u8 = null;
    defer if (root) |p| gpa.free(p);
    return discoverFrom(io, gpa, cwd, ceilings, &root, null);
}

pub fn discoverFrom(io: Io, gpa: Allocator, cwd: []const u8, ceilings: ?[]const u8, gitfile_root: *?[]const u8, across: ?[]const u8) OpenError![]const u8 {
    var cur: []const u8 = cwd;
    while (true) {
        const candidate = try std.fs.path.join(gpa, &.{ cur, ".git" });
        if (Dir.openDirAbsolute(io, candidate, .{})) |d| {
            defer d.close(io);
            if (isGitDir(io, d)) return candidate;
        } else |_| if (try readGitfile(io, gpa, cur, candidate)) |target| {
            gpa.free(candidate);
            gitfile_root.* = gpa.dupe(u8, cur) catch |e| {
                gpa.free(target);
                return e;
            };
            return target;
        }
        gpa.free(candidate);
        // A bare repository takes precedence over an enclosing work tree.
        if (Dir.openDirAbsolute(io, cur, .{})) |d| {
            defer d.close(io);
            if (isGitDir(io, d)) return gpa.dupe(u8, cur);
        } else |_| {}
        const child = cur;
        cur = std.fs.path.dirname(cur) orelse return error.NotARepository;
        const cli = @import("cli_discovery.zig");
        if (ceilings) |list| if (cli.ceiling(io, gpa, list, cur)) return error.NotARepository;
        if (!@import("refs.zig").boolean(across, false) and cli.boundary(child, cur)) return error.NotARepository;
    }
}

/// A `.git` file (submodules, linked worktrees) holds `gitdir: <path>`, relative to its directory.
pub fn readGitfile(io: Io, gpa: Allocator, base: []const u8, file: []const u8) OpenError!?[]const u8 {
    var buf: [4096]u8 = undefined;
    const text = Dir.cwd().readFile(io, file, &buf) catch return null;
    const line = std.mem.trimEnd(u8, text, "\r\n");
    if (!std.mem.startsWith(u8, line, "gitdir: ")) return null;
    const target = try std.fs.path.resolve(gpa, &.{ base, line["gitdir: ".len..] });
    var d = Dir.openDirAbsolute(io, target, .{}) catch {
        gpa.free(target);
        return null;
    };
    defer d.close(io);
    if (isGitDir(io, d)) return target;
    gpa.free(target);
    return null;
}

fn isGitDir(io: Io, dir: Dir) bool {
    dir.access(io, "HEAD", .{}) catch return false;
    // Defer validation of the shared store to open(), even when this
    // worktree lives inside a different repository.
    dir.access(io, "commondir", .{}) catch return hasStore(io, dir);
    return true;
}

fn hasStore(io: Io, dir: Dir) bool {
    dir.access(io, "objects", .{}) catch return false;
    dir.access(io, "refs", .{}) catch return false;
    return true;
}

fn readFormat(io: Io, gpa: Allocator, dir: Dir, failure: *OpenFailure, cache: *packed_store.Cache) OpenError!object.Algo {
    const text = dir.readFileAlloc(io, "config", gpa, .limited(1 << 20)) catch return .sha1;
    defer gpa.free(text);
    var cfg = try config.parsePrefix(gpa, text);
    defer cfg.deinit(gpa);
    if (cfg.bad_line) |line| {
        failure.detail = try std.fmt.allocPrint(gpa, "bad config line {d} in file .git/config", .{line});
        return error.BadConfig;
    }

    cache.midx.loaded = !@import("refs.zig").boolean(cfg.get("core", "multipackindex"), true);
    if (cfg.get("core", "deltabasecachelimit")) |v| cache.bases.limit = @intCast(@max(0, config.integer(i64, v) catch 96 << 20));
    if (cfg.get("core", "bigfilethreshold")) |v| cache.big_file = @intCast(@max(0, config.integer(i64, v) catch 512 << 20));
    const version = std.fmt.parseInt(u32, cfg.get("core", "repositoryformatversion") orelse "0", 10) catch return error.UnsupportedVersion;
    if (version > 1) return error.UnsupportedVersion;

    var algo: object.Algo = .sha1;
    for (cfg.entries.items) |e| {
        if (!std.ascii.eqlIgnoreCase(e.section, "extensions")) continue;
        if (std.ascii.eqlIgnoreCase(e.key, "objectformat")) {
            if (std.mem.eql(u8, e.value, "sha1")) {
                algo = .sha1;
            } else if (std.mem.eql(u8, e.value, "sha256")) {
                algo = .sha256;
            } else {
                failure.detail = try gpa.dupe(u8, e.value);
                return error.UnknownObjectFormat;
            }
        } else if (version == 1 and !std.ascii.eqlIgnoreCase(e.key, "worktreeconfig")) {
            failure.detail = try gpa.dupe(u8, e.key);
            return error.UnknownExtension;
        }
    }
    return algo;
}
