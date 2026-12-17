//! Shared submodule configuration and repository boundaries.
const std = @import("std");
const ci = @import("cmd_index.zig");
const cfg = @import("config.zig");
const edit = @import("config_edit.zig");
const index = @import("index.zig");
const wt = @import("worktree.zig");
const branch = @import("checkout_branch.zig");
const State = ci.State;
const Str = []const u8;
const eq = wt.eq;
const starts = wt.starts;
const fmt = branch.fmt;
const cwd = std.Io.Dir.cwd;
const Oid = @import("object.zig").Oid;

pub fn hex(s: *State, id: Oid) Str {
    var buf: [64]u8 = undefined;
    return fmt(s, "{s}", .{id.hex(&buf)});
}

pub fn relative(s: *State, from: Str, to: Str) !Str {
    return std.fs.path.relative(s.ctx.gpa, s.root, s.ctx.env, from, to);
}

pub fn kind(s: *State, file: Str) !?std.Io.File.Kind {
    const st = cwd().statFile(s.ctx.io, file, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return st.kind;
}

pub fn read(s: *State, file: Str) !?Str {
    if (try kind(s, file)) |k| {
        if (k != .file) return error.UnsafeFile;
        return try cwd().readFileAlloc(s.ctx.io, file, s.ctx.gpa, .unlimited);
    }
    return null;
}

pub fn configPath(s: *State) Str {
    return fmt(s, "{s}/config", .{@import("attr.zig").commonPath(s.repo)});
}
pub fn indexPath(s: *State) Str {
    return s.ctx.env.get("GIT_INDEX_FILE") orelse fmt(s, "{s}/index", .{s.repo.path});
}
pub fn loadIndex(s: *State) !void {
    s.idx = if (try read(s, indexPath(s))) |data| try index.Index.decode(s.ctx.gpa, s.repo.algo, data, s.ctx.err) else .{};
}

pub fn change(s: *State, data: Str, key: Str, value: ?Str) !Str {
    const a = s.ctx.gpa;
    var out: std.Io.Writer.Allocating = .init(a);
    const parsed = try cfg.parse(a, data);
    edit.change(a, &out.writer, data, &parsed, .{ .key = key, .value = value, .append = false, .multiple = false }, @import("cmd_config.zig").Filter{}) catch |e| switch (e) {
        error.Missing => return data,
        else => return e,
    };
    return out.written();
}

pub fn removeSection(s: *State, data: Str, section: Str) !Str {
    var out: std.Io.Writer.Allocating = .init(s.ctx.gpa);
    const parsed = try cfg.parse(s.ctx.gpa, data);
    edit.sectionEdit(&out.writer, data, &parsed, section, null) catch |e| switch (e) {
        error.NoSection => return data,
        else => return e,
    };
    return out.written();
}

// Hold all locks until every replacement is written. On a later publication
// error restore already published files through fresh exclusive locks.
pub const Batch = struct {
    s: *State,
    files: std.ArrayList(*File) = .empty,
    const File = struct { lock: index.Lock, original: ?Str, data: Str };
    pub fn open(b: *Batch, file: Str) !*File {
        const s = b.s;
        var lock = try index.Lock.acquire(s.ctx.io, fmt(s, "{s}.lock", .{file}), file);
        errdefer lock.deinit(s.ctx.io);
        const original = try read(s, file);
        const item = try s.ctx.gpa.create(File);
        item.* = .{ .lock = lock, .original = original, .data = original orelse "" };
        try b.files.append(s.ctx.gpa, item);
        return item;
    }
    pub fn deinit(b: *Batch) void {
        for (b.files.items) |item| item.lock.deinit(b.s.ctx.io);
    }
    pub fn commit(b: *Batch) !void {
        return b.commitIndex(null);
    }
    pub fn commitIndex(b: *Batch, idx: ?*index.Lock) !void {
        const io = b.s.ctx.io;
        if (idx) |lock| try lock.file.writeStreamingAll(io, try b.s.idx.encode(b.s.ctx.gpa, b.s.repo.algo));
        for (b.files.items) |item| try item.lock.file.writeStreamingAll(io, item.data);
        errdefer for (b.files.items) |item| {
            if (!item.lock.committed) break;
            if (item.original) |old| {
                var lock = index.Lock.acquire(io, item.lock.path, item.lock.dest) catch continue;
                defer lock.deinit(io);
                lock.commit(io, old) catch {};
            } else cwd().deleteFile(io, item.lock.dest) catch {};
        };
        for (b.files.items) |item| try item.lock.commit(io, "");
        if (idx) |lock| try lock.commit(io, "");
    }
};

pub fn set(s: *State, file: Str, key: Str, value: ?Str) !void {
    var batch = Batch{ .s = s };
    defer batch.deinit();
    const f = try batch.open(file);
    f.data = try change(s, f.data, key, value);
    try batch.commit();
}

pub fn validName(name: Str) bool {
    if (!index.validPath(name, 0o160000) or std.mem.indexOfAny(u8, name, "\r\n") != null) return false;
    var parts = std.mem.splitAny(u8, name, "/\\");
    while (parts.next()) |part| if (eq(part, "..")) return false;
    return true;
}

pub fn checkPath(s: *State, path: Str) !void {
    if (!index.validPath(path, 0o160000) or starts(path, "-")) return s.fatal("invalid submodule path '{s}'", .{path});
    for (0..path.len + 1) |i| {
        if (i < path.len and path[i] != '/') continue;
        const k = try kind(s, try s.workPath(path[0..i])) orelse break;
        if (k == .sym_link) return s.fatal("expected submodule path '{s}' not to be a symbolic link", .{path});
        if (k != .directory) return s.fatal("'{s}' already exists and is not a valid git repo", .{path});
    }
}

pub const Module = struct {
    name: Str,
    path: Str = "",
    url: ?Str = null,
    update: ?Str = null,
    tracking: ?Str = null,
    ignore: ?Str = null,
    shallow: bool = false,
    fetch: ?Str = null,

    pub fn section(m: Module, s: *State) Str {
        return fmt(s, "submodule.{s}", .{m.name});
    }
    pub fn key(m: Module, s: *State, k: Str) Str {
        return fmt(s, "submodule.{s}.{s}", .{ m.name, k });
    }
    pub fn local(m: Module, s: *State, k: Str) ?Str {
        return s.cfg.get(m.section(s), k);
    }
    pub fn dir(m: Module, s: *State) !Str {
        if (!validName(m.name)) return error.UnsafeName;
        const base = fmt(s, "{s}/modules", .{s.repo.path});
        if (try kind(s, base)) |k| if (k != .directory) return error.UnsafeModulesDirectory;
        for (0..m.name.len + 1) |i| {
            if (i < m.name.len and m.name[i] != '/') continue;
            const file = fmt(s, "{s}/{s}", .{ base, m.name[0..i] });
            const k = try kind(s, file) orelse break;
            if (k != .directory or (i < m.name.len and try kind(s, fmt(s, "{s}/HEAD", .{file})) != null)) return error.UnsafeModulesDirectory;
        }
        return fmt(s, "{s}/{s}", .{ base, m.name });
    }
    pub fn active(m: Module, s: *State) !bool {
        if (m.local(s, "active")) |v| return ci.enabled(v, false);
        if (try matchesActive(s, m.path)) |v| return v;
        return m.local(s, "url") != null;
    }
};

pub fn matchesActive(s: *State, path: Str) !?bool {
    var found = false;
    var positive = false;
    var matched = false;
    var matcher = try @import("ignore.zig").Matcher.init(s);
    for (s.cfg.entries.items) |e| {
        if (!std.ascii.eqlIgnoreCase(e.name, "submodule.active")) continue;
        if (e.implicit) {
            try s.ctx.err.writeAll("error: missing value for 'submodule.active'\n");
            continue;
        }
        found = true;
        var p = e.value;
        const exclude = starts(p, ":(exclude)") or starts(p, ":!") or starts(p, ":^");
        if (exclude) p = p[if (starts(p, ":(exclude)")) @as(usize, 10) else 2..] else positive = true;
        p = std.mem.trimEnd(u8, p, "/");
        if (eq(p, ".") or eq(p, path) or wt.below(path, p) or try matcher.glob(p, path)) {
            if (exclude) return false;
            matched = true;
        }
    }
    return if (found) matched or !positive else null;
}

pub fn validUpdate(v: Str) bool {
    return eq(v, "checkout") or eq(v, "rebase") or eq(v, "merge") or eq(v, "none");
}
pub const Modules = struct {
    items: std.ArrayList(Module) = .empty,
    pub fn find(ms: Modules, path: Str) ?Module {
        for (ms.items.items) |m| if (eq(m.path, path)) return m;
        return null;
    }
    pub fn load(s: *State) !Modules {
        const data = try moduleData(s) orelse return .{};
        return parse(s, try cfg.parse(s.ctx.gpa, data));
    }
    pub fn parse(s: *State, parsed: cfg.Config) !Modules {
        var ms = Modules{};
        for (parsed.entries.items) |e| {
            if (!std.ascii.startsWithIgnoreCase(e.section, "submodule.")) continue;
            const name = e.section[10..];
            if (!validName(name)) {
                try s.ctx.err.print("warning: ignoring suspicious submodule name: {s}\n", .{name});
                continue;
            }
            const v = e.value;
            const same = std.ascii.eqlIgnoreCase;
            if (e.implicit and (same(e.key, "path") or same(e.key, "url") or same(e.key, "ignore") or same(e.key, "update"))) return s.fatal("bad config value for '{s}'", .{e.name});
            if ((same(e.key, "path") or same(e.key, "url")) and starts(v, "-")) {
                try s.ctx.err.print("warning: ignoring '{s}' which may be interpreted as a command-line option: {s}\n", .{ e.name, v });
                continue;
            }
            const m = for (ms.items.items) |*item| {
                if (eq(item.name, name)) break item;
            } else blk: {
                const item = try ms.items.addOne(s.ctx.gpa);
                item.* = .{ .name = name };
                break :blk item;
            };
            if (same(e.key, "path")) m.path = v else if (same(e.key, "url")) m.url = v else if (same(e.key, "branch")) m.tracking = v else if (same(e.key, "update")) {
                if (!validUpdate(v)) return s.fatal("invalid value for '{s}'", .{e.name});
                m.update = v;
            } else if (same(e.key, "ignore")) m.ignore = v else if (same(e.key, "shallow")) m.shallow = ci.enabled(v, false) else if (same(e.key, "fetchrecursesubmodules")) m.fetch = v;
        }
        return ms;
    }
};

pub fn isRelative(url: Str) bool {
    return starts(url, "./") or starts(url, "../");
}
pub fn defaultRemote(s: *State) !Str {
    const b = try branch.current(s) orelse return "origin";
    return s.cfg.get(fmt(s, "branch.{s}", .{b}), "remote") orelse "origin";
}
pub fn resolveUrl(s: *State, url: Str, warn: bool) !Str {
    if (!isRelative(url)) return url;
    const key = fmt(s, "remote.{s}", .{try defaultRemote(s)});
    const base = s.cfg.get(key, "url");
    if (base == null and warn) try s.ctx.err.print("warning: could not look up configuration '{s}.url'. Assuming this repository is its own authoritative upstream.\n", .{key});
    var parent = std.mem.trimEnd(u8, base orelse s.root, "/");
    var rest = url;
    while (isRelative(rest)) {
        if (starts(rest, "./")) {
            rest = rest[2..];
            continue;
        }
        rest = rest[3..];
        const at = std.mem.lastIndexOfAny(u8, parent, "/:") orelse {
            parent = "";
            continue;
        };
        parent = parent[0 .. at + @as(usize, @intFromBool(parent[at] == ':'))];
    }
    if (starts(parent, "./")) parent = parent[2..];
    if (eq(parent, ".")) parent = "";
    return fmt(s, "{s}{s}{s}", .{ parent, if (parent.len == 0 or eq(parent, ".") or std.mem.endsWith(u8, parent, ":")) @as(Str, "") else "/", rest });
}

pub fn fileAllowed(s: *State) !bool {
    if (s.ctx.env.get("GIT_ALLOW_PROTOCOL")) |list| {
        var it = std.mem.splitScalar(u8, list, ':');
        while (it.next()) |v| if (eq(v, "file")) return true;
        return false;
    }
    // Clone has no local repository. Only inherited configuration applies.
    var env = try environment(s);
    try env.put("GIT_DIR", "/dev/null");
    var ctx = s.ctx.*;
    ctx.env = &env;
    const inherited = try @import("cmd_config.zig").read(&ctx, null);
    return eq(inherited.get("protocol.file", "allow") orelse inherited.get("protocol", "allow") orelse "user", "always");
}

pub fn environment(s: *State) !std.process.Environ.Map {
    var env = try s.ctx.env.clone(s.ctx.gpa);
    for ([_]Str{ "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_PREFIX", "GIT_ALTERNATE_OBJECT_DIRECTORIES" }) |key| _ = env.swapRemove(key);
    return env;
}

// Child commands always re-enter this executable. This also isolates command
// exit codes and process-local repository discovery from the superproject.
pub fn child(s: *State, root: Str, args: []const Str) !std.process.RunResult {
    const a = s.ctx.gpa;
    const argv = try a.alloc(Str, args.len + 1);
    argv[0] = try std.process.executablePathAlloc(s.ctx.io, a);
    @memcpy(argv[1..], args);
    const env = try environment(s);
    return std.process.run(a, s.ctx.io, .{ .argv = argv, .cwd = .{ .path = root }, .environ_map = &env });
}
pub fn ok(r: std.process.RunResult) bool {
    return r.term == .exited and r.term.exited == 0;
}
pub fn relay(s: *State, r: std.process.RunResult) !void {
    try s.ctx.out.writeAll(r.stdout);
    try s.ctx.err.writeAll(r.stderr);
    if (!ok(r)) return error.Refused;
}

fn moduleData(s: *State) !?Str {
    if (try read(s, try s.workPath(".gitmodules"))) |data| return data;
    const id = if (s.idx.find(".gitmodules")) |entry| blk: {
        if (entry.stage != 0) return null;
        break :blk entry.oid;
    } else @import("refs.zig").resolve(s.repo, "HEAD:.gitmodules", null) catch return null;
    const obj = try s.repo.readObject(&id);
    if (obj.kind != .blob) return error.InvalidGitmodules;
    return obj.data;
}

pub fn configHelper(s: *State, op: Str, args: []const [:0]const u8, by_name: bool) !void {
    const file = try s.workPath(".gitmodules");
    if (eq(op, "config-writeable")) {
        if (try kind(s, file) == null and try moduleData(s) != null) return error.Refused;
        return;
    }
    if (eq(op, "config-lookup")) {
        const refs = @import("refs.zig");
        if (args.len % 2 != 0) return error.Usage;
        var i: usize = 0;
        while (i < args.len) : (i += 2) {
            const ms = if (args[i].len == 0) try Modules.load(s) else blk: {
                const rev = try refs.resolve(s.repo, args[i], null);
                const id = try refs.treePath(s.repo, rev, ".gitmodules");
                const blob = try s.repo.readObject(&id);
                const parsed = try cfg.parsePrefix(s.ctx.gpa, blob.data);
                if (parsed.bad_line) |line| try s.ctx.err.print("error: bad config line {d} in submodule-blob {s}:.gitmodules\n", .{ line, hex(s, rev) });
                break :blk try Modules.parse(s, parsed);
            };
            for (ms.items.items) |m| {
                if (!eq(if (by_name) m.name else m.path, args[i + 1])) continue;
                try s.ctx.out.print("Submodule name: '{s}' for path '{s}'\n", .{ m.name, m.path });
                break;
            } else return error.Refused;
        }
        return;
    }
    if (args.len == 0 or !starts(args[0], "submodule.")) return error.Usage;
    const key = args[0];
    const dot = std.mem.lastIndexOfScalar(u8, key, '.') orelse return error.Usage;
    if (dot <= 10 or dot + 1 == key.len or !validName(key[10..dot])) return error.Usage;
    for (key[dot + 1 ..]) |ch| if (!cfg.nameChar(ch)) return error.Usage;
    if (eq(op, "config-list")) {
        const parsed = try cfg.parse(s.ctx.gpa, try moduleData(s) orelse return);
        if (parsed.get(key[0..dot], key[dot + 1 ..])) |v| try s.ctx.out.print("{s}\n", .{v});
    } else if (eq(op, "config-set") and args.len == 2) try set(s, file, key, args[1]) else if (eq(op, "config-unset")) try set(s, file, key, null) else return error.Usage;
}
