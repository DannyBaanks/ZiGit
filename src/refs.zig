//! Files backend. All returned names and parsed records live in the command arena.
const std = @import("std");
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
pub const Store = struct {
    repo: *const Repo,
    records: ?std.StringHashMapUnmanaged(Value) = null,

    pub fn fmt(s: *const Store, comptime format: Str, args: anytype) Str {
        return std.fmt.allocPrint(s.repo.gpa, format, args) catch @panic("out of memory");
    }

    pub fn pack(s: *Store) !*std.StringHashMapUnmanaged(Value) {
        if (s.records) |*records| return records;
        const r = s.repo;
        const bytes = r.dir.readFileAlloc(r.io, "packed-refs", r.gpa, .unlimited) catch |e| switch (e) {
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
        const stat = r.dir.statFile(r.io, name, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound, error.NotDir => return (try s.pack()).get(name) orelse .{},
            else => return e,
        };
        switch (stat.kind) {
            .directory => return (try s.pack()).get(name) orelse error.IsDir,
            .sym_link => {
                var buf: [4096]u8 = undefined;
                const path = buf[0..try r.dir.readLink(r.io, name, &buf)];
                if (!mem.startsWith(u8, path, "refs/") or !valid(path, true, false)) return error.InvalidRef;
                return .{ .target = try r.gpa.dupe(u8, path) };
            },
            .file => {},
            else => return error.InvalidRef,
        }
        const bytes = try r.dir.readFileAlloc(r.io, name, r.gpa, .limited(1 << 16));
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

    pub fn list(s: *Store) ![]Ref {
        const r = s.repo;
        var names = try (try s.pack()).clone(r.gpa);
        var dir = try r.dir.openDir(r.io, "refs", .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(r.io);
        var walker = try dir.walk(r.gpa);
        defer walker.deinit();
        while (try walker.next(r.io)) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            const name = s.fmt("refs/{s}", .{entry.path});
            if (!valid(name, false, false)) continue;
            const value = s.raw(name) catch Value{ .oid = .{ .algo = r.algo } };
            try names.put(r.gpa, name, value);
        }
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
        mem.sort(Ref, result.items, {}, Ref.less);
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

/// Shared revision parser for plumbing commands. Full hex can name a missing object.
pub fn resolve(r: *const Repo, name: Str, err: ?*std.Io.Writer) !Oid {
    var s: Store = .{ .repo = r };
    var pos = mem.indexOfAny(u8, name, "^~") orelse name.len;
    const base = if (eq(name[0..pos], "@")) "HEAD" else name[0..pos];
    var oid = r.resolve(base) catch |e| blk: {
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
