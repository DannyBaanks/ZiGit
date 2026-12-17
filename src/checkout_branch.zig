const std = @import("std");
const refs = @import("refs.zig");
const State = @import("cmd_index.zig").State;
const Oid = @import("object.zig").Oid;
const Str = []const u8;
const transaction = @import("cmd_refs.zig").transaction;
const heads = "refs/heads/";

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}
pub fn fmt(s: *State, comptime f: Str, args: anytype) Str {
    return (refs.Store{ .repo = s.repo }).fmt(f, args);
}
pub fn full(s: *State, name: Str) Str {
    return fmt(s, heads ++ "{s}", .{name});
}
pub fn current(s: *State) !?Str {
    var store = refs.Store{ .repo = s.repo };
    const name = (try store.raw("HEAD")).target orelse return null;
    return if (starts(name, heads)) name[heads.len..] else null;
}
pub fn commit(s: *State, name: Str) !Oid {
    return refs.peel(s.repo, try refs.resolve(s.repo, name, null), .commit);
}
pub fn short(s: *State, id: Oid) Str {
    var buf: [64]u8 = undefined;
    return fmt(s, "{s}", .{refs.abbrev(s.repo, id, 7, &buf)});
}
pub fn summary(s: *State, id: Oid) !Str {
    const obj = try s.repo.readObject(&id);
    const body = if (std.mem.indexOf(u8, obj.data, "\n\n")) |at| std.mem.trimStart(u8, obj.data[at + 2 ..], "\n") else "";
    return fmt(s, "{s} {s}", .{ short(s, id), std.mem.sliceTo(body, '\n') });
}

pub fn update(s: *State, msg: Str, changes: []const refs.Update) !void {
    var tx = try transaction(s.ctx, s.repo, msg, false);
    defer tx.deinit();
    try publish(s, &tx, changes);
}
fn publish(s: *State, tx: *refs.Transaction, changes: []const refs.Update) !void {
    tx.prepare(changes) catch |e| {
        if (tx.detail.len != 0) return s.fatal("{s}", .{tx.detail});
        return e;
    };
    try tx.commit();
}
fn fail(s: *State, comptime f: Str, args: anytype) !void {
    try s.ctx.err.print("error: " ++ f ++ "\n", args);
    return error.Refused;
}

pub fn check(s: *State, name: Str, force: bool, allow_current: bool) !?Oid {
    const dest = full(s, name);
    if (starts(name, "-") or eq(name, "HEAD") or !refs.valid(dest, false, false)) return s.fatal("'{s}' is not a valid branch name", .{name});
    var store = refs.Store{ .repo = s.repo };
    const previous = (try store.follow(dest)).value.oid;
    if (previous != null) {
        if (!force) return s.fatal("a branch named '{s}' already exists", .{name});
        if (!allow_current and eq(name, try current(s) orelse "")) return s.fatal("cannot force update the branch '{s}' used by worktree at '{s}'", .{ name, s.root });
    }
    return previous;
}
pub fn create(s: *State, name: Str, old: ?Oid, start: Str, id: Oid) !void {
    const msg = fmt(s, "branch: {s} {s}", .{ if (old == null) "Created from" else "Reset to", start });
    try update(s, msg, &.{.{ .name = full(s, name), .old = old orelse .{ .algo = s.repo.algo }, .new = id }});
}

fn merged(s: *State, tip: Oid) !bool {
    var pending: std.ArrayList(Oid) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const a = s.ctx.gpa;
    try pending.append(a, try commit(s, "HEAD"));
    while (pending.pop()) |id| {
        if (id.eql(tip)) return true;
        const obj = try s.repo.readObject(&id);
        var lines = std.mem.tokenizeScalar(u8, obj.data, '\n');
        _ = lines.next();
        while (lines.next()) |line| {
            if (!starts(line, "parent ")) break;
            if (!(try seen.getOrPut(a, line[7..])).found_existing) try pending.append(a, try Oid.parseHex(s.repo.algo, line[7..]));
        }
    }
    return false;
}
fn list(s: *State, cur: Str, all: bool, verbose: bool, pattern: ?Str) !void {
    var store = refs.Store{ .repo = s.repo };
    const entries = try store.list();
    var width: usize = 0;
    const detached = if (cur.len == 0) fmt(s, "(HEAD detached at {s})", .{short(s, try commit(s, "HEAD"))}) else "";
    width = detached.len;
    for (entries) |r| {
        if (starts(r.name, heads)) width = @max(width, r.name.len - heads.len) else if (all and starts(r.name, "refs/remotes/")) width = @max(width, r.name.len - 5);
    }
    if (detached.len != 0 and pattern == null) try row(s, detached, true, try commit(s, "HEAD"), width, verbose);
    for (entries) |r| {
        const n = if (starts(r.name, heads)) r.name[heads.len..] else if (all and starts(r.name, "refs/remotes/")) r.name[5..] else continue;
        if (pattern) |pat| if (!eq(pat, n) and !(std.mem.endsWith(u8, pat, "*") and starts(n, pat[0 .. pat.len - 1]))) continue;
        try row(s, n, eq(n, cur), r.value.oid.?, width, verbose);
    }
}
fn row(s: *State, name: Str, active: bool, id: Oid, width: usize, verbose: bool) !void {
    const w = s.ctx.out;
    try w.print("{s} {s}", .{ if (active) "*" else " ", name });
    if (verbose) {
        try w.splatByteAll(' ', width - name.len + 1);
        try w.writeAll(try summary(s, id));
    }
    try w.writeByte('\n');
}

pub fn run(s: *State, args: []const [:0]const u8) !void {
    const cur = try current(s) orelse "";
    var mode: u8 = 0;
    var force = false;
    var all = false;
    var verbose = false;
    var names: std.ArrayList(Str) = .empty;
    var opts = true;
    for (args) |arg| {
        if (!opts or !starts(arg, "-")) {
            try names.append(s.ctx.gpa, arg);
            continue;
        }
        if (eq(arg, "--")) {
            opts = false;
            continue;
        }
        if (eq(arg, "--show-current")) {
            if (cur.len != 0) try s.ctx.out.print("{s}\n", .{cur});
            return;
        }
        const flags: Str = if (eq(arg, "--list")) "l" else if (eq(arg, "--all")) "a" else if (eq(arg, "--verbose")) "v" else if (eq(arg, "--force")) "f" else if (eq(arg, "--delete")) "d" else if (eq(arg, "--move")) "m" else if (eq(arg, "--copy")) "c" else arg[1..];
        for (flags) |c| switch (c) {
            'a' => all = true,
            'v' => verbose = true,
            'f' => force = true,
            'l', 'd', 'm', 'c', 'D', 'M', 'C' => {
                if (mode != 0 and mode != std.ascii.toLower(c)) return s.usage("branch");
                mode = std.ascii.toLower(c);
                force = force or std.ascii.isUpper(c);
            },
            else => return s.usage("branch"),
        };
    }
    const n = names.items;
    if (mode == 'l' or all or (mode == 0 and n.len == 0)) return list(s, cur, all, verbose, if (n.len == 0) null else n[0]);
    if (n.len == 0 and (mode == 'm' or mode == 'c')) return s.fatal("branch name required", .{});
    if (n.len == 0 or (mode != 'd' and n.len > 2)) return s.usage("branch");
    var store = refs.Store{ .repo = s.repo };
    if (mode == 'd') {
        for (n) |name| {
            const ref = full(s, name);
            if (!refs.valid(ref, false, false)) return fail(s, "branch '{s}' not found", .{name});
            if (eq(name, cur)) return fail(s, "cannot delete branch '{s}' used by worktree at '{s}'", .{ name, s.root });
            const tip = (try store.follow(ref)).value.oid orelse return fail(s, "branch '{s}' not found", .{name});
            if (!force and !try merged(s, tip)) return fail(s, "the branch '{s}' is not fully merged.\nIf you are sure you want to delete it, run 'git branch -D {s}'", .{ name, name });
            var del = try transaction(s.ctx, s.repo, "", false);
            defer del.deinit();
            del.pack_on_delete = true;
            try publish(s, &del, &.{.{ .name = ref, .old = tip, .new = .{ .algo = s.repo.algo }, .no_deref = true }});
            try s.ctx.out.print("Deleted branch {s} (was {s}).\n", .{ name, short(s, tip) });
        }
        return;
    }
    if (mode == 0) {
        const old = try check(s, n[0], force, false);
        const start = if (n.len == 2) n[1] else "HEAD";
        const id = commit(s, start) catch return s.fatal("not a valid object name: '{s}'", .{start});
        return create(s, n[0], old, start, id);
    }
    const from = if (n.len == 2) n[0] else cur;
    const to = n[n.len - 1];
    const source = full(s, from);
    const dest = full(s, to);
    if (!refs.valid(source, false, false)) return s.fatal("no branch named '{s}'", .{from});
    const tip = (try store.follow(source)).value.oid orelse {
        if (mode == 'm' and eq(from, cur)) {
            _ = try check(s, to, force, false);
            return update(s, "", &.{.{ .name = "HEAD", .target = dest }});
        }
        return s.fatal("no branch named '{s}'", .{from});
    };
    if (eq(from, to)) return;
    const previous = try check(s, to, force, false);
    const msg = fmt(s, "Branch: {s} {s} to {s}", .{ if (mode == 'm') "renamed" else "copied", source, dest });
    {
        var tx = try transaction(s.ctx, s.repo, msg, false);
        defer tx.deinit();
        const history = s.repo.commonDir().readFileAlloc(s.ctx.io, fmt(s, "logs/{s}", .{source}), s.ctx.gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => "",
            else => return e,
        };
        tx.inherit_log = .{ .dest = dest, .history = history, .tip = tip };
        const changes = [_]refs.Update{ .{ .name = dest, .old = previous orelse .{ .algo = s.repo.algo }, .new = tip }, .{ .name = source, .old = tip, .new = .{ .algo = s.repo.algo }, .no_deref = true } };
        try publish(s, &tx, changes[0..if (mode == 'm') @as(usize, 2) else 1]);
    }
    if (mode == 'm' and eq(cur, from)) try update(s, msg, &.{.{ .name = "HEAD", .target = dest }});
}
