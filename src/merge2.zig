//! Conflict identities are raw hashes of ordered, NUL-terminated side
//! pairs. Context belongs to the image, never to the identity.
const std = @import("std");
const mem = std.mem;
const ci = @import("cmd_index.zig");
const State = ci.State;
const index = @import("index.zig");
const Batch = @import("merge_store.zig").Batch;
const m = @import("merge.zig");
const mf = @import("merge_file.zig");
const diff = @import("diff.zig");
const fmt = @import("checkout_branch.zig").fmt;
const Str = []const u8;
const Buf = std.ArrayList(u8);
const Args = []const [:0]const u8;
const Map = std.StringArrayHashMapUnmanaged(Str);
fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}

const Image = struct { id: Str, data: Str };
fn marker(l: Str) u8 {
    if (l.len < 8 or mem.indexOfScalar(u8, "<|=>", l[0]) == null or !mem.allEqual(u8, l[0..7], l[0]) or !std.ascii.isWhitespace(l[7])) return 0;
    if ((l[0] == '<' or l[0] == '>') and l[7] != ' ') return 0;
    return l[0];
}
const Parser = struct {
    a: mem.Allocator,
    lines: []const Str,
    pos: usize = 0,
    pairs: Buf = .empty,
    fn hunk(p: *Parser, out: *Buf, depth: usize) !void {
        if (depth > 64) return error.Malformed;
        var parts = [_]Buf{ .empty, .empty, .empty };
        var side: usize = 0;
        while (p.pos < p.lines.len) {
            const line = p.lines[p.pos];
            p.pos += 1;
            switch (marker(line)) {
                '<' => try p.hunk(&parts[side], depth + 1),
                '|' => if (side == 0) {
                    side = 1;
                } else return error.Malformed,
                '=' => if (side != 2) {
                    side = 2;
                } else return error.Malformed,
                '>' => {
                    if (side != 2) return error.Malformed;
                    if (mem.lessThan(u8, parts[2].items, parts[0].items)) mem.swap(Buf, &parts[0], &parts[2]);
                    try out.appendSlice(p.a, "<<<<<<<\n");
                    for ([_]usize{ 0, 2 }) |i| {
                        if (i == 2) try out.appendSlice(p.a, "=======\n");
                        try out.appendSlice(p.a, parts[i].items);
                        if (depth == 0) {
                            try p.pairs.appendSlice(p.a, parts[i].items);
                            try p.pairs.append(p.a, 0);
                        }
                    }
                    return out.appendSlice(p.a, ">>>>>>>\n");
                },
                else => try parts[side].appendSlice(p.a, line),
            }
        }
        return error.Malformed;
    }
};
fn normalize(s: *State, bytes: Str) !?Image {
    const a = s.ctx.gpa;
    var p = Parser{ .a = a, .lines = try diff.split(a, bytes) };
    var out: Buf = .empty;
    while (p.pos < p.lines.len) {
        const l = p.lines[p.pos];
        p.pos += 1;
        if (marker(l) == '<') try p.hunk(&out, 0) else try out.appendSlice(a, l);
    }
    if (p.pairs.items.len == 0) return null;
    const id = @import("object.zig").hashWithHeader(s.repo.algo, "", p.pairs.items);
    return .{ .id = m.hex(s, id), .data = out.items };
}
fn cache(s: *State, key: Str, file: Str) Str {
    const n = mem.indexOfScalar(u8, key, '.') orelse key.len;
    return fmt(s, "rr-cache/{s}/{s}{s}", .{ key[0..n], file, key[n..] });
}
fn valid(s: *State, key: Str) bool {
    const n = s.repo.algo.hexLen();
    if (key.len < n) return false;
    for (key[0..n]) |c| if (!@import("object.zig").isLowerHex(c)) return false;
    if (key.len == n) return true;
    if (key[n] != '.' or key.len == n + 1) return false;
    for (key[n + 1 ..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}
fn pending(s: *State) !Map {
    var map: Map = .empty;
    var it = mem.tokenizeScalar(u8, try m.read(s, "MERGE_RR") orelse "", 0);
    while (it.next()) |rec| {
        const tab = mem.indexOfScalar(u8, rec, '\t') orelse return error.BadMergeRR;
        if (!valid(s, rec[0..tab]) or !index.validPath(rec[tab + 1 ..], 0o100644)) return error.BadMergeRR;
        try map.put(s.ctx.gpa, rec[tab + 1 ..], rec[0..tab]);
    }
    return map;
}
fn less(_: void, a: Str, b: Str) bool {
    return mem.lessThan(u8, a, b);
}
fn save(b: *Batch, map: Map) !void {
    const s = b.s;
    var data: Buf = .empty;
    const paths = try s.ctx.gpa.dupe(Str, map.keys());
    mem.sort(Str, paths, {}, less);
    for (paths) |path| try data.print(s.ctx.gpa, "{s}\t{s}\x00", .{ map.get(path).?, path });
    try b.state("MERGE_RR", data.items);
}
fn remove(b: *Batch, key: Str) !void {
    for ([_]Str{ "preimage", "postimage", "thisimage" }) |name| try b.state(cache(b.s, key, name), null);
}
fn cleanup(s: *State, key: Str) void {
    s.repo.dir.deleteDir(s.ctx.io, fmt(s, "rr-cache/{s}", .{mem.sliceTo(key, '.')})) catch {};
}
fn expire(s: *State, resolved: bool) !u64 {
    const raw = s.cfg.get("gc", if (resolved) "rerereresolved" else "rerereunresolved") orelse if (resolved) @as(Str, "60") else "15";
    const days = std.fmt.parseInt(u64, raw, 10) catch return @import("cmd_maint.zig").expire(s.ctx, raw);
    return @import("log_date.zig").now(s.ctx) -| days *| 86400;
}
fn gc(s: *State, b: *Batch) !void {
    const io = s.ctx.io;
    var root = try s.repo.dir.openDir(io, "rr-cache", .{ .iterate = true, .follow_symlinks = false });
    defer root.close(io);
    var it = root.iterate();
    var deleted: std.ArrayList(Str) = .empty;
    while (try it.next(io)) |dir| {
        if (dir.kind != .directory or dir.name.len != s.repo.algo.hexLen() or !valid(s, dir.name)) continue;
        var sub = try root.openDir(io, dir.name, .{ .iterate = true, .follow_symlinks = false });
        defer sub.close(io);
        var files = sub.iterate();
        while (try files.next(io)) |f| {
            if (!mem.startsWith(u8, f.name, "preimage")) continue;
            const key = fmt(s, "{s}{s}", .{ dir.name, f.name[8..] });
            if (!valid(s, key)) continue;
            const post = sub.statFile(io, fmt(s, "postimage{s}", .{f.name[8..]}), .{}) catch |e| if (e == error.FileNotFound) null else return e;
            const st = post orelse try sub.statFile(io, f.name, .{});
            if (@divFloor(st.mtime.nanoseconds, std.time.ns_per_s) < try expire(s, post != null)) {
                try remove(b, key);
                try deleted.append(s.ctx.gpa, key);
            }
        }
    }
    try b.finish("", &.{});
    for (deleted.items) |key| cleanup(s, key);
}

const Stages = struct {
    entries: [3]?index.Entry = .{ null, null, null },
    fn get(s: *State, path: Str) Stages {
        var st: Stages = .{};
        for (s.idx.entries.items[s.idx.lower(path)..]) |e| {
            if (!eq(path, e.path) or e.stage == 0) break;
            st.entries[e.stage - 1] = e;
        }
        return st;
    }
    fn usable(st: Stages) bool {
        for (st.entries[1..]) |entry| {
            const e = entry orelse return false;
            if (e.stat.mode & 0o170000 != 0o100000) return false;
        }
        return true;
    }
    fn image(st: Stages, s: *State) !?Image {
        var blobs: [3]Str = undefined;
        for (st.entries, 0..) |e, i| blobs[i] = if (e) |v| (try s.repo.readObject(&v.oid)).data else "";
        const result = try mf.merge(s.ctx.gpa, blobs[1], blobs[0], blobs[2], .{ .labels = .{ "a", "b", "c" } });
        return normalize(s, result.data);
    }
};
const opts = mf.Options{ .labels = .{ "", "", "" } };
fn work(s: *State, path: Str) !?Str {
    const st = try s.stat(path, null) orelse return null;
    if (st.mode & 0o170000 != 0o100000) return null;
    return try std.Io.Dir.cwd().readFileAlloc(s.ctx.io, try s.workPath(path), s.ctx.gpa, .unlimited);
}
fn selected(s: *State, args: Args, path: Str) !bool {
    if (args.len == 0) return true;
    for (args) |arg| {
        if (eq(arg, "--")) continue;
        const p = mem.trimEnd(u8, try s.normalize(arg), "/");
        if (p.len == 0 or eq(p, path) or (mem.startsWith(u8, path, p) and path.len > p.len and path[p.len] == '/')) return true;
    }
    return false;
}
fn process(s: *State, b: *Batch, map: *Map, forget: ?Args, auto: bool) !bool {
    const a = s.ctx.gpa;
    var paths: std.StringArrayHashMapUnmanaged(void) = .empty;
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var touched: Map = .empty;
    var staged = false;
    for (map.keys()) |path| try paths.put(a, path, {});
    for (s.idx.entries.items) |e| if (e.stage == 2) try paths.put(a, e.path, {});
    // After add, forget reconstructs the conflict from REUC without
    // publishing unmerged entries or replacing the staged resolution.
    if (forget != null) for (s.idx.undo.items) |u| {
        if (u.modes[1] != 0 and u.modes[2] != 0) try paths.put(a, u.path, {});
    };
    outer: for (paths.keys()) |path| {
        var st = Stages.get(s, path);
        if (forget != null and !st.usable()) {
            if (s.idx.resolveUndo(path)) |u| {
                for (&st.entries, 0..) |*slot, i| slot.* = u.entry(i);
            }
        }
        const prev = map.get(path);
        const bytes = try work(s, path) orelse continue;
        var img: ?Image = null;
        if (forget) |spec| {
            if (!st.usable() or !try selected(s, spec, path)) continue;
            img = try st.image(s);
        } else {
            img = normalize(s, bytes) catch |e| if (e == error.Malformed) continue else return e;
            if (img == null) {
                if (prev) |key| {
                    try b.state(cache(s, key, "postimage"), bytes);
                    try s.ctx.err.print("Recorded resolution for '{s}'.\n", .{path});
                    _ = map.orderedRemove(path);
                }
                continue;
            }
            if (!st.usable()) continue;
        }
        const image = img orelse continue;
        var slot: ?Str = null;
        var n: usize = 0;
        while (true) : (n += 1) {
            const key = if (n == 0) image.id else fmt(s, "{s}.{d}", .{ image.id, n });
            if (used.contains(key)) continue;
            const pre = try m.read(s, cache(s, key, "preimage"));
            const post = try m.read(s, cache(s, key, "postimage"));
            if (pre == null and post == null) {
                slot = key;
                break;
            }
            if (pre == null or post == null) continue;
            const result = try mf.merge(a, image.data, pre.?, post.?, opts);
            if (result.conflicts != 0) continue;
            if (forget != null) {
                try b.state(cache(s, key, "preimage"), image.data);
                try b.state(cache(s, key, "thisimage"), image.data);
                try b.state(cache(s, key, "postimage"), null);
                try map.put(a, path, key);
                try used.put(a, key, {});
                try s.ctx.err.print("Updated preimage for '{s}'\nForgot resolution for '{s}'\n", .{ path, path });
            } else {
                try touched.put(a, key, image.data);
                const mode = st.entries[1].?.stat.mode;
                try b.workBytes(path, result.data, mode, auto);
                if (auto) {
                    try s.idx.put(a, .{ .path = path, .stat = .{ .mode = mode }, .oid = try s.repo.writeObject(.blob, result.data) });
                    staged = true;
                }
                _ = map.orderedRemove(path);
                try s.ctx.err.print("{s} '{s}' using previous resolution.\n", .{ if (auto) @as(Str, "Staged") else "Resolved", path });
            }
            continue :outer;
        }
        if (forget != null) {
            try s.ctx.err.print("error: no remembered resolution for '{s}'\n", .{path});
            continue;
        }
        if (prev) |key| if (eq(mem.sliceTo(key, '.'), image.id)) {
            slot = key;
        };
        try used.put(a, slot.?, {});
        try map.put(a, path, slot.?);
        try b.state(cache(s, slot.?, "preimage"), image.data);
        try s.ctx.err.print("Recorded preimage for '{s}'\n", .{path});
    }
    for (touched.keys(), touched.values()) |key, data| {
        try b.state(cache(s, key, "thisimage"), data);
        const post = cache(s, key, "postimage");
        try b.state(post, (try m.read(s, post)).?);
    }
    return staged;
}

pub fn option(arg: Str, auto: *?bool) bool {
    if (eq(arg, "--rerere-autoupdate")) auto.* = true else if (eq(arg, "--no-rerere-autoupdate")) auto.* = false else return false;
    return true;
}
pub fn run(s: *State, cmd: Str, args: Args, auto: ?bool) !void {
    const io = s.ctx.io;
    const cfg = try @import("cmd_config.zig").effective(s.ctx, @import("attr.zig").commonPath(s.repo));
    const exists = if (s.repo.dir.access(io, "rr-cache", .{})) true else |_| false;
    if (!ci.enabled(cfg.get("rerere", "enabled"), exists)) return;
    if (!exists) try s.repo.dir.createDir(io, "rr-cache", .default_dir);
    const saved = s.cfg;
    s.cfg = cfg;
    defer s.cfg = saved;
    var b = Batch{ .s = s };
    defer b.deinit();
    if (eq(cmd, "gc")) return gc(s, &b);
    var map = try pending(s);
    if (eq(cmd, "clear")) {
        for (map.values()) |key| if (try m.read(s, cache(s, key, "postimage")) == null) try remove(&b, key);
        try b.state("MERGE_RR", null);
        try b.finish("", &.{});
        for (map.values()) |key| cleanup(s, key);
        return;
    }
    const w = s.ctx.out;
    if (eq(cmd, "status") or eq(cmd, "diff")) {
        for (map.keys(), map.values()) |path, key| {
            if (eq(cmd, "status")) {
                try w.print("{s}\n", .{path});
                continue;
            }
            const pre = try m.read(s, cache(s, key, "preimage")) orelse continue;
            const cur = try work(s, path) orelse continue;
            try w.print("--- a/{s}\n+++ b/{s}\n", .{ path, path });
            const script = try diff.compare(s.ctx.gpa, pre, cur, .{ .indent = false });
            try script.unified(w, .{ .indent = false, .function_context = false });
        }
        return;
    }
    b = try Batch.begin(s);
    if (eq(cmd, "remaining")) {
        var last: Str = "";
        for (s.idx.entries.items) |e| {
            if (e.stage == 0 or eq(e.path, last)) continue;
            last = e.path;
            if (map.contains(last) or !Stages.get(s, last).usable()) try w.print("{s}\n", .{last});
        }
        return;
    }
    const forget = eq(cmd, "forget");
    if (forget and args.len == 0) try s.ctx.err.writeAll("warning: 'git rerere forget' without paths is deprecated\n");
    const staged = try process(s, &b, &map, if (forget) args else null, auto orelse ci.enabled(cfg.get("rerere", "autoupdate"), false));
    if (!staged) {
        b.lock.?.deinit(io);
        b.lock = null;
    }
    try save(&b, map);
    try b.finish("", &.{});
}

// commit already holds the index lock and has checked that all paths are
// staged. Use that snapshot and combine state cleanup with cache publication.
pub fn afterCommit(s: *State, merging: bool) !void {
    var b = Batch{ .s = s };
    defer b.deinit();
    if (merging) try m.clear(&b, &.{ "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "AUTO_MERGE" });
    if (ci.enabled(s.cfg.get("rerere", "enabled"), if (s.repo.dir.access(s.ctx.io, "rr-cache", .{})) true else |_| false)) {
        var map = try pending(s);
        _ = try process(s, &b, &map, null, false);
        try save(&b, map);
    }
    try b.finish("", &.{});
}
pub fn secondParent(s: *State) !?@import("object.zig").Oid {
    const raw = try m.read(s, "MERGE_HEAD") orelse return null;
    const id = try @import("object.zig").Oid.parseHex(s.repo.algo, mem.trimEnd(u8, raw, "\n"));
    _ = try @import("log.zig").Record.read(s.repo, id);
    return id;
}
