//! Files backend. All returned names and parsed records live in the command arena.
const std = @import("std");
const worktree = @import("refs_worktree.zig");
const object = @import("object.zig");
const Repo = @import("repo.zig").Repo;
const Oid = object.Oid;
const Str = []const u8;
const mem = std.mem;

fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}

pub fn valid(name: Str, onelevel: bool, pattern: bool) bool {
    if (name.len == 0 or eq(name, "@") or name[name.len - 1] == '.') return false;
    if (!onelevel and mem.indexOfScalar(u8, name, '/') == null) return false;
    if (mem.indexOf(u8, name, "..") != null or mem.indexOf(u8, name, "@{") != null) return false;
    var wildcard = pattern;
    for (name) |c| switch (c) {
        0...32, 127, '~', '^', ':', '?', '[', '\\' => return false,
        '*' => {
            if (!wildcard) return false;
            wildcard = false;
        },
        else => {},
    };
    var parts = mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.' or mem.endsWith(u8, part, ".lock")) return false;
    }
    return true;
}

// Also used by --exists and deletion, which allow malformed but safe refs.
pub fn safe(name: Str) bool {
    if (name.len == 0 or mem.indexOfScalar(u8, name, 0) != null) return false;
    var parts = mem.splitScalar(u8, name, '/');
    while (parts.next()) |p| {
        if (p.len == 0 or eq(p, ".") or eq(p, "..") or mem.endsWith(u8, p, ".lock")) return false;
    }
    return true;
}

fn deletable(name: Str) bool {
    if (mem.startsWith(u8, name, "refs/")) return true;
    for (name) |c| if (c != '_' and !std.ascii.isUpper(c)) return false;
    return name.len > 0;
}

pub const Value = struct {
    oid: ?Oid = null,
    target: ?Str = null,
    peeled: ?Oid = null,
};

pub const Ref = struct {
    name: Str,
    value: Value,
    fn less(_: void, a: Ref, b: Ref) bool {
        return mem.lessThan(u8, a.name, b.name);
    }
};

pub const Match = struct {
    name: Str,
    oid: Oid,
    ambiguous: bool = false,
};

const prefixes = [_]Str{ "", "refs/", "refs/tags/", "refs/heads/", "refs/remotes/", "refs/remotes/" };
// Resolve the root once for the complete name, including while creating
// parent directories. A private refs/bisect/ path starts with "refs" too.
fn shared(name: Str) bool {
    const ref = if (mem.startsWith(u8, name, "logs/")) name[5..] else name;
    return eq(name, "packed-refs") or worktree.sharedRef(ref);
}

fn refDir(r: *const Repo, name: Str) Dir {
    return if (shared(name)) r.commonDir() else r.dir;
}

fn refRoot(r: *const Repo, name: Str) Str {
    if (r.common) |c| if (shared(name)) return c.path;
    return r.path;
}

pub const Store = struct {
    repo: *const Repo,
    records: ?std.StringHashMapUnmanaged(Value) = null,

    pub fn fmt(s: *const Store, comptime format: Str, args: anytype) Str {
        return std.fmt.allocPrint(s.repo.gpa, format, args) catch @panic("out of memory");
    }

    pub fn pack(s: *Store) !*std.StringHashMapUnmanaged(Value) {
        if (s.records) |*records| return records;
        const r = s.repo;
        const bytes = r.commonDir().readFileAlloc(r.io, "packed-refs", r.gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => "",
            else => return e,
        };
        const n = r.algo.hexLen();
        var records: std.StringHashMapUnmanaged(Value) = .empty;
        var previous: ?*Value = null;
        var lines = mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line[0] == '#') continue;
            if (line[0] == '^') {
                const v = previous orelse return error.BadPackedRefs;
                v.peeled = try Oid.parseHex(r.algo, line[1..]);
                previous = null;
                continue;
            }
            if (line.len <= n + 1 or line[n] != ' ' or !safe(line[n + 1 ..])) return error.BadPackedRefs;
            const entry = try records.getOrPut(r.gpa, line[n + 1 ..]);
            if (entry.found_existing) return error.BadPackedRefs;
            entry.value_ptr.* = .{ .oid = try Oid.parseHex(r.algo, line[0..n]) };
            previous = entry.value_ptr;
        }
        s.records = records;
        return &s.records.?;
    }

    pub fn raw(s: *Store, name: Str) !Value {
        if (!safe(name)) return error.InvalidRef;
        const r = s.repo;
        const dir = refDir(r, name);
        const stat = dir.statFile(r.io, name, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound, error.NotDir => return (try s.pack()).get(name) orelse .{},
            else => return e,
        };
        switch (stat.kind) {
            .directory => return (try s.pack()).get(name) orelse error.IsDir,
            .sym_link => {
                var buf: [4096]u8 = undefined;
                const path = buf[0..try dir.readLink(r.io, name, &buf)];
                if (!mem.startsWith(u8, path, "refs/") or !valid(path, true, false)) return error.InvalidRef;
                return .{ .target = try r.gpa.dupe(u8, path) };
            },
            .file => {},
            else => return error.InvalidRef,
        }
        const bytes = try dir.readFileAlloc(r.io, name, r.gpa, .limited(1 << 16));
        const line = mem.trimEnd(u8, bytes, " \r\n\t");
        if (mem.startsWith(u8, line, "ref:")) {
            const target = mem.trimStart(u8, line[4..], " \t");
            if (!valid(target, true, false)) return error.InvalidRef;
            return .{ .target = target };
        }
        const n = r.algo.hexLen();
        if (line.len < n or (line.len > n and !std.ascii.isWhitespace(line[n]))) return error.InvalidRef;
        var lower: [64]u8 = undefined;
        return .{ .oid = try Oid.parseHex(r.algo, std.ascii.lowerString(&lower, line[0..n])) };
    }

    /// A missing last component is meaningful (unborn branch).
    pub fn follow(s: *Store, name: Str) !Ref {
        var at = name;
        for (0..5) |_| {
            const v = s.raw(at) catch |e| switch (e) {
                error.IsDir => Value{},
                else => return e,
            };
            at = v.target orelse return .{ .name = at, .value = v };
        }
        return error.TooDeep;
    }

    fn collect(s: *Store, names: *std.StringHashMapUnmanaged(Value), common: bool) !void {
        const r = s.repo;
        const root = if (common) r.commonDir() else r.dir;
        var dir = root.openDir(r.io, "refs", .{ .iterate = true, .follow_symlinks = false }) catch |err| {
            if (!common and err == error.FileNotFound) return;
            return err;
        };
        defer dir.close(r.io);
        var walker = try dir.walk(r.gpa);
        defer walker.deinit();
        while (try walker.next(r.io)) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            const name = s.fmt("refs/{s}", .{entry.path});
            if (!valid(name, false, false)) continue;
            if (r.common != null and worktree.sharedRef(name) != common) continue;
            const value = s.raw(name) catch Value{ .oid = .{ .algo = r.algo } };
            try names.put(r.gpa, name, value);
        }
    }

    pub fn list(s: *Store) ![]Ref {
        const r = s.repo;
        var names = try (try s.pack()).clone(r.gpa);
        try s.collect(&names, true);
        if (r.common != null) try s.collect(&names, false);
        var result: std.ArrayList(Ref) = .empty;
        var it = names.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            var value = entry.value_ptr.*;
            if (value.target != null) {
                const dest = s.follow(name) catch continue;
                value.oid = dest.value.oid orelse continue;
                value.target = dest.name;
            }
            try result.append(r.gpa, .{ .name = name, .value = value });
        }
        // Unique names need no stable tie break. Avoid block sort's large stack buffer.
        mem.sortUnstable(Ref, result.items, {}, Ref.less);
        return result.items;
    }

    fn candidate(s: *Store, i: usize, name: Str) Str {
        return s.fmt("{s}{s}{s}", .{ prefixes[i], name, if (i == 5) "/HEAD" else "" });
    }

    pub fn lookup(s: *Store, name: Str) ?Match {
        if (!valid(name, true, false)) return null;
        var result: ?Match = null;
        for (0..prefixes.len) |i| {
            const ref = s.follow(s.candidate(i, name)) catch continue;
            const oid = ref.value.oid orelse continue;
            if (result) |*match| {
                match.ambiguous = true;
                break;
            }
            result = .{ .name = ref.name, .oid = oid };
        }
        return result;
    }

    pub fn shorten(s: *Store, name: Str) Str {
        var i: usize = prefixes.len;
        while (i > 1) {
            i -= 1;
            if (!mem.startsWith(u8, name, prefixes[i])) continue;
            var part = name[prefixes[i].len..];
            if (i == 5) {
                if (!mem.endsWith(u8, part, "/HEAD")) continue;
                part = part[0 .. part.len - 5];
            }
            for (0..prefixes.len) |j| {
                if (i == j) continue;
                const other = s.follow(s.candidate(j, part)) catch continue;
                if (other.value.oid != null) break;
            } else return part;
        }
        return name;
    }
};

pub fn peel(r: *const Repo, start: Oid, want: ?object.Kind) !Oid {
    var oid = start;
    for (0..64) |_| {
        const obj = try r.readObject(&oid);
        defer obj.deinit(r.gpa);
        if (obj.kind == want or (want == null and obj.kind != .tag)) return oid;
        const key: Str = switch (obj.kind) {
            .tag => "object ",
            .commit => if (want == .tree) "tree " else return error.WrongType,
            else => return error.WrongType,
        };
        if (!mem.startsWith(u8, obj.data, key) or obj.data.len < key.len + r.algo.hexLen()) return error.InvalidOid;
        oid = try Oid.parseHex(r.algo, obj.data[key.len..][0..r.algo.hexLen()]);
    }
    return error.TooDeep;
}

fn parent(r: *const Repo, start: Oid, index: usize) !Oid {
    const id = try peel(r, start, .commit);
    if (index == 0) return id;
    const obj = try r.readObject(&id);
    defer obj.deinit(r.gpa);
    var lines = mem.splitScalar(u8, obj.data, '\n');
    _ = lines.next();
    var n = index;
    while (lines.next()) |line| {
        if (!mem.startsWith(u8, line, "parent ")) break;
        n -= 1;
        if (n == 0) return Oid.parseHex(r.algo, line[7..]);
    }
    return error.NotFound;
}

pub fn previousBranch(r: *const Repo, name: Str) !Str {
    if (!mem.startsWith(u8, name, "@{-") or !mem.endsWith(u8, name, "}")) return error.NotFound;
    var n = try std.fmt.parseInt(usize, name[3 .. name.len - 1], 10);
    if (n == 0) return error.NotFound;
    const bytes = try r.dir.readFileAlloc(r.io, "logs/HEAD", r.gpa, .unlimited);
    var lines = mem.splitBackwardsScalar(u8, bytes, '\n');
    const prefix = "\tcheckout: moving from ";
    while (lines.next()) |line| {
        const at = mem.indexOf(u8, line, prefix) orelse continue;
        const rest = line[at + prefix.len ..];
        const end = mem.indexOf(u8, rest, " to ") orelse continue;
        n -= 1;
        if (n == 0) return rest[0..end];
    }
    return error.NotFound;
}

fn logRevision(s: *Store, base: Str, at: usize, err: ?*std.Io.Writer) !Oid {
    const r = s.repo;
    const which = base[at + 2 .. base.len - 1];
    const ref = s.lookup(if (at == 0) "HEAD" else base[0..at]) orelse return error.NotFound;
    const name = if (eq(base[0..at], "HEAD")) "HEAD" else ref.name;
    const data = try refDir(r, name).readFileAlloc(r.io, s.fmt("logs/{s}", .{name}), r.gpa, .unlimited);
    var n = std.fmt.parseInt(usize, which, 10) catch {
        const secs = try @import("refs_date.zig").parse(which);
        return logAt(s, data, name, base[0..at], ref.oid, secs, err);
    };
    const index = n;
    var lines = mem.splitBackwardsScalar(u8, data, '\n');
    const width = r.algo.hexLen();
    while (lines.next()) |line| {
        if (line.len < width * 2 + 1) continue;
        if (n == 0) return Oid.parseHex(r.algo, line[width + 1 ..][0..width]);
        n -= 1;
    }
    if (err) |w| try w.print("fatal: log for '{s}' only has {d} entries\n", .{ if (at == 0) s.shorten(name) else base[0..at], index - n });
    return error.LogTooShort;
}

fn logAt(s: *Store, data: Str, name: Str, label: Str, current: Oid, when: u64, err: ?*std.Io.Writer) !Oid {
    const r = s.repo;
    const width = r.algo.hexLen();
    const dates = @import("refs_date.zig");
    var lines = mem.splitBackwardsScalar(u8, data, '\n');
    var next_old: ?Oid = null;
    var first: ?Oid = null;
    var first_time: u64 = 0;
    var first_zone: Str = "";
    while (lines.next()) |line| {
        if (line.len < width * 2 + 2) continue;
        const ident = line[width * 2 + 2 ..];
        const end = mem.indexOfScalar(u8, ident, '\t') orelse ident.len;
        var fields = mem.tokenizeAny(u8, ident[0..end], " >");
        const gt = mem.lastIndexOfScalar(u8, ident[0..end], '>') orelse continue;
        fields.index = gt + 1;
        const stamp = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
        const zone = fields.next() orelse continue;
        const old = try Oid.parseHex(r.algo, line[0..width]);
        const new = try Oid.parseHex(r.algo, line[width + 1 ..][0..width]);
        if (stamp <= when) {
            if (next_old) |next| {
                if (!next.eql(new)) if (err) |w| try w.print("warning: log for ref {s} has gap after {s}\n", .{ name, try dates.describe(r.gpa, stamp, zone) });
            } else if (stamp != when and !current.eql(new)) {
                if (err) |w| try w.print("warning: log for ref {s} unexpectedly ended on {s}\n", .{ name, try dates.describe(r.gpa, stamp, zone) });
                return current;
            }
            return new;
        }
        first = if (old.eql(.{ .algo = r.algo })) new else old;
        first_time = stamp;
        first_zone = zone;
        next_old = old;
    }
    const id = first orelse return error.NotFound;
    if (err) |w| try w.print("warning: log for '{s}' only goes back to {s}\n", .{ label, try dates.describe(r.gpa, first_time, first_zone) });
    return id;
}

pub fn treePath(r: *const Repo, start: Oid, path: Str) !Oid {
    var oid = try peel(r, start, .tree);
    if (path.len == 0) return oid;
    var parts = mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        const obj = try r.readObject(&oid);
        defer obj.deinit(r.gpa);
        if (obj.kind != .tree) return error.NotFound;
        var entries = @import("tree.zig").iterate(r.algo, obj.data);
        oid = while (try entries.next()) |entry| {
            if (eq(entry.name, part)) break entry.oid;
        } else return error.NotFound;
    }
    return oid;
}

/// Shared revision parser for plumbing commands. Full hex can name a missing object.
pub fn resolve(r: *const Repo, input: Str, err: ?*std.Io.Writer) !Oid {
    if (mem.startsWith(u8, input, ":/") and input.len > 2) return @import("history.zig").search(r, input[2..]);
    const after = if (mem.indexOf(u8, input, "@{")) |at| (mem.indexOfScalarPos(u8, input, at, '}') orelse at) else 0;
    const colon = mem.indexOfScalarPos(u8, input, after, ':') orelse input.len;
    const name = input[0..colon];
    var s: Store = .{ .repo = r };
    var pos = mem.indexOfAny(u8, name, "^~") orelse name.len;
    const raw = name[0..pos];
    const base = if (eq(raw, "@")) "HEAD" else if (mem.startsWith(u8, raw, "@{-")) try previousBranch(r, raw) else raw;
    var oid = if (mem.endsWith(u8, base, "}") and mem.indexOf(u8, base, "@{") != null)
        try logRevision(&s, base, mem.indexOf(u8, base, "@{").?, err)
    else
        r.resolve(base) catch |e| blk: {
            const match = s.lookup(base) orelse return e;
            if (match.ambiguous) if (err) |w| try w.print("warning: refname '{s}' is ambiguous.\n", .{base});
            break :blk match.oid;
        };
    while (pos < name.len) {
        const op = name[pos];
        if (op != '^' and op != '~') return error.NotFound;
        pos += 1;
        if (op == '^' and pos < name.len and name[pos] == '{') {
            const end = mem.indexOfScalarPos(u8, name, pos, '}') orelse return error.NotFound;
            const kind = name[pos + 1 .. end];
            pos = end + 1;
            if (eq(kind, "object")) {
                _ = try r.readHeader(&oid);
            } else {
                const want = if (kind.len == 0) null else object.Kind.parse(kind) orelse return error.NotFound;
                oid = peel(r, oid, want) catch |e| {
                    if (e == error.WrongType) if (err) |w| {
                        const actual = peel(r, oid, .tree) catch try peel(r, oid, null);
                        try w.print("error: {s}: expected {s} type, but the object dereferences to {t} type\n", .{ name[0..pos], kind, (try r.readHeader(&actual)).kind });
                    };
                    return e;
                };
            }
            continue;
        }
        const begin = pos;
        while (pos < name.len and std.ascii.isDigit(name[pos])) pos += 1;
        const n = if (begin == pos) 1 else try std.fmt.parseInt(u32, name[begin..pos], 10);
        if (op == '^' or n == 0) {
            oid = try parent(r, oid, n);
        } else {
            for (0..n) |_| oid = try parent(r, oid, 1);
        }
    }
    if (colon < input.len) return treePath(r, oid, input[colon + 1 ..]);
    return oid;
}

pub fn abbrev(r: *const Repo, oid: Oid, requested: usize, buf: *[64]u8) Str {
    const hex = oid.hex(buf);
    var n = @max(4, requested);
    while (n < hex.len) : (n += 1) {
        const other = r.resolve(hex[0..n]) catch |e| switch (e) {
            error.Ambiguous => continue,
            else => return hex[0..n],
        };
        if (other.eql(oid)) return hex[0..n];
    }
    return hex;
}

const config = @import("config.zig");
const Ident = @import("commit.zig").Ident;
const Dir = std.Io.Dir;

pub fn readConfig(r: *const Repo) !config.Config {
    const bytes = r.commonDir().readFileAlloc(r.io, "config", r.gpa, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return e,
    };
    return config.parse(r.gpa, bytes);
}

pub fn boolean(v: ?Str, default: bool) bool {
    const text = v orelse return default;
    return std.ascii.eqlIgnoreCase(text, "true") or std.ascii.eqlIgnoreCase(text, "yes") or std.ascii.eqlIgnoreCase(text, "on") or (std.fmt.parseInt(i32, text, 10) catch 0) != 0;
}

pub const Update = struct {
    name: Str,
    new: ?Oid = null, // null means verify, all zeros means delete
    old: ?Oid = null,
    target: ?Str = null,
    no_deref: bool = false,
    symbolic_only: bool = false,
};

const Lock = struct {
    name: Str,
    dir: Dir,
    path: Str,
    file: ?std.Io.File,
    via_head: ?Str = null,
    action: enum { hold, replace, remove } = .hold,
    published: bool = false,
    log_backup: ?Str = null,

    fn write(l: *Lock, io: std.Io, data: Str) !void {
        try l.file.?.writeStreamingAll(io, data);
        l.action = .replace;
    }

    fn publish(l: *Lock, io: std.Io) !void {
        const base = std.fs.path.basename(l.name);
        switch (l.action) {
            .hold => {},
            .replace => {
                try l.dir.rename(l.path, l.dir, base, io);
                l.published = true;
            },
            .remove => l.dir.deleteFile(io, base) catch |e| switch (e) {
                error.FileNotFound => {},
                else => return e,
            },
        }
    }
};

const busy =
    \\File exists.
    \\
    \\Another git process seems to be running in this repository, e.g.
    \\an editor opened by 'git commit'. Please make sure all processes
    \\are terminated then try again. If it still fails, a git process
    \\may have crashed in this repository earlier:
    \\remove the file manually to continue.
;

/// The caller must run deinit before exiting, including on prepare/commit failure.
/// Each pathname is published atomically. As in Git, readers may see a partial
/// transaction while a sequence of independent renames is being published.
pub const Transaction = struct {
    hook: @import("sign_hooks.zig").Transaction = .{},
    store: Store,
    cfg: *const config.Config,
    ident: Ident,
    msg: Str = "",
    force_log: bool = false,
    pack_on_delete: bool = false,
    // Branch copy/rename inherits the source history before appending.
    replace_log: ?struct { dest: Str, data: Str, previous: Str } = null,
    inherit_log: ?struct { dest: Str, history: Str, tip: Oid } = null,
    detail: Str = "",
    dirs: std.StringHashMapUnmanaged(Dir) = .empty,
    locks: std.ArrayList(*Lock) = .empty,
    groups: std.ArrayList(struct { begin: usize, end: usize }) = .empty,
    deletions: std.ArrayList(*Lock) = .empty,
    created: std.ArrayList(struct { root: Dir, path: Str }) = .empty,
    packed_lock: ?*Lock = null,
    committed: bool = false,
    aborted: bool = false,

    fn fail(tx: *Transaction, comptime format: Str, args: anytype) error{RefFailure} {
        tx.detail = tx.store.fmt(format, args);
        return error.RefFailure;
    }

    pub fn deinit(tx: *Transaction) void {
        defer tx.hook.finish(tx);
        const r = tx.store.repo;
        for (tx.locks.items) |l| {
            if (l.file) |f| f.close(r.io);
            if (!l.published) l.dir.deleteFile(r.io, l.path) catch {};
            if (tx.committed and l.action == .remove) prune(r, l.name);
        }
        var dirs = tx.dirs.valueIterator();
        while (dirs.next()) |d| d.close(r.io);
        while (tx.created.pop()) |created| {
            const path = created.path;
            // A successful explicit abort leaves the prepared ref directories.
            if (tx.aborted and mem.startsWith(u8, path, "refs/")) continue;
            created.root.deleteDir(r.io, path) catch {};
        }
    }

    fn prune(r: *const Repo, name: Str) void {
        const ref = if (mem.startsWith(u8, name, "logs/")) name[5..] else name;
        if (!mem.startsWith(u8, ref, "refs/")) return;
        var path = name;
        while (std.fs.path.dirname(path)) |dir| {
            const relative = dir[name.len - ref.len ..];
            if (mem.countScalar(u8, relative, '/') < 2) break;
            refDir(r, name).deleteDir(r.io, dir) catch break;
            path = dir;
        }
    }

    // Pin the parent and refuse symlink traversal while creating the lock.
    fn parentDir(tx: *Transaction, name: Str) !Dir {
        const r = tx.store.repo;
        const root = refDir(r, name);
        const parent_path = std.fs.path.dirname(name) orelse return root;
        if (tx.dirs.get(parent_path)) |d| return d;
        var dir = root;
        var owned = false;
        errdefer if (owned) dir.close(r.io);
        var parts = mem.splitScalar(u8, name, '/');
        while (parts.next()) |part| {
            const end = part.ptr - name.ptr + part.len;
            if (end == name.len) break;
            const next = dir.openDir(r.io, part, .{ .follow_symlinks = false }) catch |e| blk: {
                if (e != error.FileNotFound) return e;
                try tx.created.ensureUnusedCapacity(r.gpa, 1);
                if (dir.createDir(r.io, part, .default_dir)) {
                    tx.created.appendAssumeCapacity(.{ .root = root, .path = name[0..end] });
                } else |err| if (err != error.PathAlreadyExists) return err;
                break :blk try dir.openDir(r.io, part, .{ .follow_symlinks = false });
            };
            if (owned) dir.close(r.io);
            owned = true;
            dir = next;
        }
        try tx.dirs.put(r.gpa, parent_path, dir);
        return dir;
    }

    fn lock(tx: *Transaction, name: Str, via: ?Str) !*Lock {
        const r = tx.store.repo;
        if (!safe(name)) return error.InvalidRef;
        for (tx.locks.items) |l| {
            if (!eq(l.name, name)) continue;
            if (l.via_head) |branch| return tx.fail("multiple updates for 'HEAD' (including one via its referent '{s}') are not allowed", .{branch});
            if (via) |sym| if (!eq(sym, name)) return tx.fail("multiple updates for '{s}' (including one via symref '{s}') are not allowed", .{ name, sym });
            return tx.fail("multiple updates for ref '{s}' not allowed", .{name});
        }
        const dir = try tx.parentDir(name);
        const path = tx.store.fmt("{s}.lock", .{std.fs.path.basename(name)});
        const l = try r.gpa.create(Lock);
        try tx.locks.ensureUnusedCapacity(r.gpa, 1);
        const file = dir.createFile(r.io, path, .{ .exclusive = true }) catch |e| {
            const prefix = if (via) |ref| tx.store.fmt("cannot lock ref '{s}': ", .{ref}) else "";
            const denied = e == error.AccessDenied or e == error.PermissionDenied;
            if (denied and mem.startsWith(u8, name, "logs/")) {
                const cwd = try std.process.currentPathAlloc(r.io, r.gpa);
                const root = refRoot(r, name);
                const dir_path = if (eq(cwd, std.fs.path.dirname(root) orelse "")) std.fs.path.basename(root) else root;
                return tx.fail("cannot update the ref '{s}': unable to append to '{s}/{s}': Permission denied", .{ name[5..], dir_path, name });
            }
            const why: Str = if (e == error.PathAlreadyExists) busy else if (denied) "Permission denied" else @errorName(e);
            return tx.fail("{s}Unable to create '{s}/{s}.lock': {s}", .{ prefix, refRoot(r, name), name, why });
        };
        l.* = .{ .name = name, .dir = dir, .path = path, .file = file };
        tx.locks.appendAssumeCapacity(l);
        return l;
    }

    fn log(tx: *Transaction, name: Str, old: Oid, new: Oid) !void {
        const r = tx.store.repo;
        const path = tx.store.fmt("logs/{s}", .{name});
        const mode = tx.cfg.get("core", "logAllRefUpdates");
        const enabled = boolean(mode, !boolean(tx.cfg.get("core", "bare"), false));
        const usual = eq(name, "HEAD") or mem.startsWith(u8, name, "refs/heads/") or mem.startsWith(u8, name, "refs/remotes/") or mem.startsWith(u8, name, "refs/notes/");
        const create = tx.force_log or std.ascii.eqlIgnoreCase(mode orelse "", "always") or (enabled and usual);
        if (!create) refDir(r, name).access(r.io, path, .{}) catch return;
        const l = try tx.lock(path, null);
        const inherit = if (tx.inherit_log) |source| eq(name, source.dest) else false;
        const previous = if (inherit) tx.inherit_log.?.history else l.dir.readFileAlloc(r.io, std.fs.path.basename(name), r.gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => "",
            else => return e,
        };
        if (tx.replace_log) |replacement| if (eq(name, replacement.dest)) {
            if (!eq(previous, replacement.previous)) return error.LogChanged;
            return l.write(r.io, replacement.data);
        };
        // Do not mark this lock for publication until both writes succeed.
        try l.file.?.writeStreamingAll(r.io, previous);
        const who = tx.ident;
        var a: [64]u8 = undefined;
        var b: [64]u8 = undefined;
        var line: std.Io.Writer.Allocating = .init(r.gpa);
        const w = &line.writer;
        try w.print("{s} {s} {s} <{s}> {s}", .{ (if (inherit) tx.inherit_log.?.tip else old).hex(&a), new.hex(&b), who.name, who.email, who.date });
        var words = mem.tokenizeAny(u8, tx.msg, " \t\r\n\x0b\x0c");
        var sep: u8 = '\t';
        while (words.next()) |word| {
            try w.writeByte(sep);
            try w.writeAll(word);
            sep = ' ';
        }
        try w.writeByte('\n');
        try l.write(r.io, line.written());
    }

    fn conflict(tx: *Transaction, name: Str, other: Str) error{RefFailure} {
        return tx.fail("cannot lock ref '{s}': '{s}' exists; cannot create '{s}'", .{ name, other, name });
    }

    fn checkPath(tx: *Transaction, name: Str) !void {
        const r = tx.store.repo;
        var ancestor = std.fs.path.dirname(name);
        while (ancestor) |p| : (ancestor = std.fs.path.dirname(p)) {
            if ((try tx.store.pack()).contains(p)) return tx.conflict(name, p);
            const st = refDir(r, name).statFile(r.io, p, .{ .follow_symlinks = false }) catch continue;
            if (st.kind != .directory) return tx.conflict(name, p);
        }
        const prefix = tx.store.fmt("{s}/", .{name});
        var keys = (try tx.store.pack()).keyIterator();
        while (keys.next()) |other| if (mem.startsWith(u8, other.*, prefix)) return tx.conflict(name, other.*);
        const st = refDir(r, name).statFile(r.io, name, .{ .follow_symlinks = false }) catch return;
        if (st.kind == .directory) {
            for (try tx.store.list()) |ref| if (mem.startsWith(u8, ref.name, prefix)) return tx.conflict(name, ref.name);
            // An empty leftover directory can be replaced by a loose ref.
            if (mem.startsWith(u8, name, "refs/")) refDir(r, name).deleteDir(r.io, name) catch return error.IsDir;
        }
    }

    fn stage(tx: *Transaction, u: Update) !void {
        const r = tx.store.repo;
        const zero: Oid = .{ .algo = r.algo };
        const deleting = if (u.new) |id| id.eql(zero) else false;
        if (!safe(u.name) or (if (deleting) !deletable(u.name) else !valid(u.name, true, false)))
            return tx.fail("refusing to update ref with bad name '{s}'", .{u.name});
        var name = u.name;
        var chain: [5]Str = undefined;
        var depth: usize = 0;
        var l: *Lock = undefined;
        var value: Value = undefined;
        while (depth < chain.len) : (depth += 1) {
            if (deleting and !deletable(name)) return tx.fail("refusing to update ref with bad name '{s}'", .{name});
            try tx.checkPath(name);
            l = try tx.lock(name, if (u.target != null) null else u.name);
            // Read after O_EXCL so a racing writer cannot invalidate the CAS.
            tx.store.records = null;
            value = tx.store.raw(name) catch |e| switch (e) {
                error.IsDir => .{},
                error.InvalidOid, error.InvalidRef => return tx.fail("cannot lock ref '{s}': unable to resolve reference '{s}': reference broken", .{ u.name, name }),
                else => return e,
            };
            if (u.symbolic_only and value.target == null) return tx.fail("Cannot delete {s}, not a symbolic ref", .{name});
            if (value.target == null or u.no_deref or u.target != null) break;
            chain[depth] = name;
            name = value.target.?;
        } else return error.TooDeep;

        const old = if (value.target != null) blk: {
            const ref = tx.store.follow(name) catch break :blk zero;
            break :blk ref.value.oid orelse zero;
        } else value.oid orelse zero;
        var a: [64]u8 = undefined;
        var b: [64]u8 = undefined;
        if (u.old) |expect| {
            if (!expect.eql(old)) {
                if (expect.eql(zero)) return tx.fail("cannot lock ref '{s}': reference already exists", .{u.name});
                if (old.eql(zero)) return tx.fail("cannot lock ref '{s}': unable to resolve reference '{s}'", .{ u.name, name });
                return tx.fail("cannot lock ref '{s}': is at {s} but expected {s}", .{ u.name, old.hex(&a), expect.hex(&b) });
            }
        }
        if (u.target) |target| {
            if (!valid(target, true, false)) return error.InvalidRef;
            try l.write(r.io, tx.store.fmt("ref: {s}\n", .{target}));
            const dest = tx.store.follow(target) catch return;
            // Git reports a failed symref log append but still sets the ref.
            if (dest.value.oid) |id| tx.log(name, old, id) catch |err| {
                const why: Str = switch (err) {
                    error.NoSpaceLeft => "No space left on device",
                    error.InputOutput => "Input/output error",
                    else => return err,
                };
                tx.detail = tx.store.fmt("unable to append to '{s}/logs/{s}': {s}", .{ refRoot(r, name), name, why });
            };
            return;
        }
        // A verify has no direct write, but Git records the indirect
        // log-only update with a null new oid and no update message.
        const new = u.new orelse zero;
        const msg = tx.msg;
        defer tx.msg = msg;
        if (u.new == null) tx.msg = "";
        if (deleting) {
            if (tx.packed_lock == null) tx.packed_lock = try tx.lock("packed-refs", null);
            l.action = .remove;
            const path = tx.store.fmt("logs/{s}", .{name});
            if (refDir(r, name).access(r.io, path, .{})) {
                const log_lock = try tx.lock(path, null);
                log_lock.action = .remove;
            } else |_| {}
        } else if (u.new != null and (!new.eql(old) or value.target != null or tx.inherit_log != null or tx.replace_log != null)) {
            const hex = new.hex(&a);
            const hdr = r.readHeader(&new) catch return tx.fail("cannot update ref '{s}': trying to write ref '{s}' with nonexistent object {s}", .{ name, name, hex });
            if ((eq(name, "HEAD") or mem.startsWith(u8, name, "refs/heads/")) and hdr.kind != .commit)
                return tx.fail("cannot update ref '{s}': trying to write non-commit object {s} to branch '{s}'", .{ name, hex, name });
            try l.write(r.io, tx.store.fmt("{s}\n", .{hex}));
            try tx.log(name, old, new);
        }
        for (chain[0..depth]) |sym| try tx.log(sym, old, new);
        if (!eq(u.name, "HEAD") and !eq(name, "HEAD")) {
            const head = tx.store.raw("HEAD") catch return;
            if (head.target) |target| {
                if (eq(target, name) or eq(target, u.name)) {
                    const head_lock = try tx.lock("HEAD", "HEAD");
                    head_lock.via_head = name;
                    try tx.log("HEAD", old, new);
                }
            }
        }
    }

    pub fn prepare(tx: *Transaction, updates: []const Update) !void {
        try tx.prepareLocks(updates);
        try tx.hook.prepare(tx, updates);
    }

    fn prepareLocks(tx: *Transaction, updates: []const Update) !void {
        // Detect conflicting transaction names before publishing anything.
        // Otherwise a staged child could turn its parent's destination into
        // a directory and make the parent's later rename fail.
        var requested: std.StringHashMapUnmanaged(void) = .empty;
        for (updates) |u| try requested.put(tx.store.repo.gpa, u.name, {});
        for (updates, 0..) |u, i| {
            var ancestor = std.fs.path.dirname(u.name);
            while (ancestor) |p| : (ancestor = std.fs.path.dirname(p)) {
                if (!requested.contains(p)) continue;
                const first = for (updates[0..i]) |prev| {
                    if (eq(prev.name, p)) break p;
                } else u.name;
                const second = if (eq(first, p)) u.name else p;
                return tx.fail("cannot lock ref '{s}': cannot process '{s}' and '{s}' at the same time", .{ first, first, second });
            }
        }
        for (updates) |u| {
            const begin = tx.locks.items.len;
            try tx.stage(u);
            // All deletions share a single packed-refs rename. Keep their
            // indirect log updates together until that rename succeeds.
            const zero: Oid = .{ .algo = tx.store.repo.algo };
            if (u.new != null and u.new.?.eql(zero)) {
                try tx.deletions.appendSlice(tx.store.repo.gpa, tx.locks.items[begin..]);
            } else {
                try tx.groups.append(tx.store.repo.gpa, .{ .begin = begin, .end = tx.locks.items.len });
            }
            // The directory entry keeps the lock alive. Release descriptors
            // as we go, leaving only the packed rewrite open until the end.
            for (tx.locks.items[begin..]) |item| {
                if (item == tx.packed_lock) continue;
                item.file.?.close(tx.store.repo.io);
                item.file = null;
            }
        }
        const l = tx.packed_lock orelse return;
        // Re-read under packed-refs.lock and remove both the record and its
        // optional peeled line, preserving unrelated entries and header traits.
        const r = tx.store.repo;
        tx.store.records = null;
        const records = try tx.store.pack();
        var changed = false;
        for (tx.locks.items) |item| {
            if (item.action == .remove and records.remove(item.name)) changed = true;
        }
        if (!changed) {
            if (tx.pack_on_delete) r.commonDir().access(r.io, "packed-refs", .{}) catch |err| {
                if (err != error.FileNotFound) return err;
                try l.write(r.io, "# pack-refs with: peeled fully-peeled sorted \n");
            };
            return;
        }
        const bytes = try r.commonDir().readFileAlloc(r.io, "packed-refs", r.gpa, .unlimited);
        var lines = mem.tokenizeScalar(u8, bytes, '\n');
        var keep = true;
        var output: std.Io.Writer.Allocating = .init(r.gpa);
        while (lines.next()) |line| {
            if (line[0] != '^') keep = line[0] == '#' or records.contains(line[r.algo.hexLen() + 1 ..]);
            if (keep) try output.writer.print("{s}\n", .{line});
        }
        try l.write(r.io, output.written());
    }

    // Finish one update while its ref lock is still held. If the ref or
    // another log fails, restore the logs without allocating or writing data
    // on a possibly full disk. Never undo a ref after releasing its lock.
    fn publishGroup(tx: *Transaction, group: []*Lock) !void {
        const io = tx.store.repo.io;
        var complete = false;
        defer for (group) |l| {
            const base = std.fs.path.basename(l.name);
            if (l.log_backup) |backup| {
                if (!complete and l.published) {
                    l.dir.rename(backup, l.dir, base, io) catch {};
                } else l.dir.deleteFile(io, backup) catch {};
            } else if (!complete and l.published and mem.startsWith(u8, l.name, "logs/")) {
                l.dir.deleteFile(io, base) catch {};
            }
        };
        for (group) |l| {
            if (l.action != .replace or !mem.startsWith(u8, l.name, "logs/")) continue;
            const backup = tx.store.fmt("{s}.lock", .{l.path});
            if (l.dir.hardLink(std.fs.path.basename(l.name), l.dir, backup, io, .{})) {
                l.log_backup = backup;
            } else |err| if (err != error.FileNotFound) return err;
            try l.publish(io);
        }
        for (group) |l| {
            if (l.action == .replace and !l.published) try l.publish(io);
        }
        complete = true;
    }

    pub fn stageResetLog(tx: *Transaction, head: Oid) !void {
        tx.msg = "reset: moving to HEAD";
        tx.force_log = false;
        try tx.log("HEAD", head, head);
    }

    pub fn stageShallow(tx: *Transaction, boundary: anytype, seen: anytype) !void {
        const r = tx.store.repo;
        const l = try tx.lock("shallow", null);
        const previous = r.commonDir().readFileAlloc(r.io, "shallow", r.gpa, .limited(64 << 20)) catch |e| if (e == error.FileNotFound) "" else return e;
        var out: std.Io.Writer.Allocating = .init(r.gpa);
        var lines = std.mem.tokenizeScalar(u8, previous, '\n');
        while (lines.next()) |line| {
            if (!seen.contains(try Oid.parseHex(r.algo, line))) try out.writer.print("{s}\n", .{line});
        }
        for (boundary.keys()) |id| try out.writer.print("{x}\n", .{id.bytes()});
        if (out.written().len == 0) l.action = .remove else try l.write(r.io, out.written());
    }

    pub fn stageFetchHead(tx: *Transaction, data: Str) !void {
        const l = try tx.lock("FETCH_HEAD", null);
        try l.write(tx.store.repo.io, data);
    }

    /// Keep every lock until the whole transport batch has succeeded.
    pub fn commitAtomic(tx: *Transaction) !void {
        const io = tx.store.repo.io;
        defer for (tx.locks.items) |l| {
            const base = std.fs.path.basename(l.name);
            if (l.log_backup) |backup| {
                if (!tx.committed and l.published) {
                    l.dir.rename(backup, l.dir, base, io) catch {};
                } else l.dir.deleteFile(io, backup) catch {};
            } else if (!tx.committed and l.published) l.dir.deleteFile(io, base) catch {};
            l.published = false; // The original lock is still present.
        };
        for (tx.locks.items) |l| {
            if (l.action == .hold) continue;
            const base = std.fs.path.basename(l.name);
            const backup = tx.store.fmt("{s}.old.lock", .{l.path});
            if (l.dir.hardLink(base, l.dir, backup, io, .{})) {
                l.log_backup = backup;
            } else |err| if (err != error.FileNotFound) return err;
            if (l.action == .remove) {
                if (l.log_backup == null) continue;
                try l.dir.deleteFile(io, base);
            } else {
                const tmp = tx.store.fmt("{s}.new.lock", .{l.path});
                try l.dir.hardLink(l.path, l.dir, tmp, io, .{});
                errdefer l.dir.deleteFile(io, tmp) catch {};
                try l.dir.rename(tmp, l.dir, base, io);
            }
            l.published = true;
        }
        tx.committed = true;
    }

    pub fn commit(tx: *Transaction) !void {
        for (tx.groups.items) |group| try tx.publishGroup(tx.locks.items[group.begin..group.end]);
        if (tx.deletions.items.len != 0) {
            try tx.publishGroup(tx.deletions.items);
            for (tx.deletions.items) |l| {
                if (l.action == .remove) try l.publish(tx.store.repo.io);
            }
        }
        tx.committed = true;
    }
};
