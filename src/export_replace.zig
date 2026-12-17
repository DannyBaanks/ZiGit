const std = @import("std");
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const refs = @import("refs.zig");
const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;
const tr = @import("transport.zig");
const fmt = tr.fmt;
const starts = tr.starts;
const eq = tr.eq;
const Str = []const u8;
const prefix = "refs/replace/";
pub const Map = std.AutoHashMapUnmanaged(Oid, Oid);

pub fn rawCommand(cmd: Str) bool {
    for ([_]Str{ "replace", "pack-objects", "index-pack", "unpack-objects", "verify-pack", "fsck", "fsck-objects", "maintenance", "multi-pack-index", "prune", "gc", "repack", "upload-pack", "receive-pack", "fetch", "push", "clone", "bundle", "fast-import", "commit-graph", "update-server-info" }) |name| if (eq(cmd, name)) return true;
    return false;
}

// Snapshot once per repository. Transient Store allocations never escape.
pub fn load(r: *Repo, env: *const std.process.Environ.Map) !void {
    if (env.contains("GIT_NO_REPLACE_OBJECTS")) return;
    const dir = r.commonDir();
    dir.access(r.io, "refs/replace", .{}) catch {
        dir.access(r.io, "packed-refs", .{}) catch return;
    };
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    var local = r.*;
    local.gpa = arena.allocator();
    var use = refs.boolean((try refs.readConfig(&local)).get("core", "usereplacerefs"), true);
    var params = env.get("GIT_CONFIG_PARAMETERS") orelse "";
    while (params.len > 0) {
        const pair = try @import("cli_config.zig").next(local.gpa, &params);
        if (std.ascii.eqlIgnoreCase(pair.key, "core.usereplacerefs")) use = refs.boolean(pair.value, true);
    }
    if (!use) return;
    var store = refs.Store{ .repo = &local };
    for (try store.list()) |ref| {
        if (!starts(ref.name, prefix)) continue;
        const from = Oid.parseHex(r.algo, ref.name[prefix.len..]) catch continue;
        try r.replacements.put(r.gpa, from, ref.value.oid orelse continue);
    }
}

pub fn resolve(r: *const Repo, id: Oid) Repo.ReadError!Oid {
    var actual = id;
    for (0..5) |_| actual = r.replacements.get(actual) orelse return actual;
    return error.ReadFailed;
}

fn reject(c: *Ctx, comptime pattern: Str, args: anytype) error{ReplaceFailed} {
    c.err.print("error: " ++ pattern ++ "\n", args) catch {};
    return error.ReplaceFailed;
}

const Command = struct {
    c: *Ctx,
    store: refs.Store,
    force: bool = false,

    fn list(self: *Command, pattern: Str, format: Str) !void {
        const c = self.c;
        const r = self.store.repo;
        var glob = @import("ignore.zig").Glob{ .allocator = c.gpa };
        if (!eq(format, "short") and !eq(format, "medium") and !eq(format, "long")) return reject(c, "invalid replace format '{s}'\nvalid formats are 'short', 'medium' and 'long'", .{format});
        for (try self.store.list()) |ref| {
            if (!starts(ref.name, prefix)) continue;
            const name = ref.name[prefix.len..];
            if (!try glob.glob(pattern, name)) continue;
            const id = ref.value.oid orelse continue;
            if (eq(format, "long")) {
                const original = try Oid.parseHex(r.algo, name);
                try c.out.print("{s} ({t}) -> {x} ({t})\n", .{ name, (try r.readHeader(&original)).kind, id.bytes(), (try r.readHeader(&id)).kind });
            } else if (eq(format, "medium")) try c.out.print("{s} -> {x}\n", .{ name, id.bytes() }) else try c.out.print("{s}\n", .{name});
        }
    }
    fn target(self: *Command, name: Str) !Oid {
        return refs.resolve(self.store.repo, name, self.c.err) catch reject(self.c, "failed to resolve '{s}' as a valid ref", .{name});
    }
    fn apply(self: *Command, updates: []const refs.Update) !void {
        var tx = try @import("cmd_refs.zig").transaction(self.c, self.store.repo, "replace", false);
        defer tx.deinit();
        tx.prepare(updates) catch |err| return reject(self.c, "{s}", .{if (tx.detail.len > 0) tx.detail else @errorName(err)});
        tx.commitAtomic() catch |err| return reject(self.c, "{s}", .{if (tx.detail.len > 0) tx.detail else @errorName(err)});
    }
    fn update(self: *Command, from: Oid, to: Oid) !refs.Update {
        const name = fmt(self.c, prefix ++ "{x}", .{from.bytes()});
        const old = (try self.store.raw(name)).oid;
        if (!self.force and old != null) return reject(self.c, "replace ref '{s}' already exists", .{name});
        return .{ .name = name, .new = to, .old = old orelse Oid{ .algo = from.algo }, .no_deref = true };
    }
    fn delete(self: *Command, arg: Str) !void {
        const from = try self.target(arg);
        const name = fmt(self.c, prefix ++ "{x}", .{from.bytes()});
        const old = (try self.store.raw(name)).oid orelse return reject(self.c, "replace ref '{x}' not found", .{from.bytes()});
        try self.apply(&.{.{ .name = name, .old = old, .new = Oid{ .algo = from.algo }, .no_deref = true }});
        try self.c.out.print("Deleted replace ref '{x}'\n", .{from.bytes()});
    }
    fn graft(self: *Command, words: []const Str, converting: bool) !refs.Update {
        const c = self.c;
        const r = self.store.repo;
        if (words.len == 0) return error.Usage;
        var ids: std.ArrayList(Oid) = .empty;
        for (words, 0..) |name, i| {
            const id = refs.resolve(r, name, null) catch return reject(c, "not a valid object name: '{s}'", .{name});
            const commit = refs.peel(r, id, .commit) catch {
                if (r.readHeader(&id)) |h| try c.err.print("error: object {x} is a {t}, not a commit\n", .{ id.bytes(), h.kind }) else |_| {}
                return reject(c, "could not parse {s}{s}", .{ name, if (i == 0) @as(Str, "") else " as a commit" });
            };
            try ids.append(c.gpa, commit);
        }
        const original = ids.items[0];
        const raw = (try r.readObject(&original)).data;
        const end = mem.indexOf(u8, raw, "\n\n") orelse return error.MalformedCommit;
        var lines = mem.splitScalar(u8, raw[0..end], '\n');
        var result: std.Io.Writer.Allocating = .init(c.gpa);
        const w = &result.writer;
        try w.print("{s}\n", .{lines.next().?});
        for (ids.items[1..]) |parent| try w.print("parent {x}\n", .{parent.bytes()});
        var skip = false;
        while (lines.next()) |line| {
            if (!starts(line, " ")) skip = starts(line, "parent ") or starts(line, "gpgsig ") or starts(line, "gpgsig-sha256 ");
            if (skip) continue;
            if (starts(line, "mergetag object ")) {
                const target_id = try Oid.parseHex(r.algo, line[16..]);
                for (ids.items[1..]) |parent| {
                    if (parent.eql(target_id)) break;
                } else return reject(c, "cannot remove parent referenced by a mergetag", .{});
            }
            try w.print("{s}\n", .{line});
        }
        try w.writeAll(raw[end + 1 ..]);
        const new = try r.writeObject(.commit, result.written());
        if (original.eql(new) and converting) return error.Unchanged;
        if (original.eql(new)) return reject(c, "new commit is the same as the old one: '{x}'", .{original.bytes()});
        return self.update(original, new);
    }
    fn convert(self: *Command) !void {
        const c = self.c;
        const dir = self.store.repo.commonDir();
        const file = "info/grafts";
        const data = dir.readFileAlloc(c.io, file, c.gpa, .unlimited) catch return error.Rejected;
        var lines = mem.tokenizeScalar(u8, data, '\n');
        var updates: std.ArrayList(refs.Update) = .empty;
        while (lines.next()) |line| {
            if (starts(line, "#")) continue;
            var parts = mem.tokenizeAny(u8, line, " \t\r");
            var words: std.ArrayList(Str) = .empty;
            while (parts.next()) |v| try words.append(c.gpa, v);
            if (words.items.len == 0) continue;
            const u = self.graft(words.items, true) catch |err| if (err == error.Unchanged) continue else return reject(c, "could not convert the following graft: '{s}'", .{line});
            try updates.append(c.gpa, u);
        }
        try self.apply(updates.items);
        try dir.deleteFile(c.io, file);
    }
};

pub fn run(c: *Ctx, args: []const [:0]const u8) !void {
    var repo = c.openRepo();
    var cmd = Command{ .c = c, .store = .{ .repo = &repo } };
    var words: std.ArrayList(Str) = .empty;
    const Op = enum { create, list, delete, graft, convert };
    var op: Op = .create;
    var format: ?Str = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!starts(arg, "-")) try words.append(c.gpa, arg) else if (eq(arg, "-f") or eq(arg, "--force")) cmd.force = true else if (starts(arg, "--format=")) format = arg[9..] else if (eq(arg, "--format")) {
            i += 1;
            if (i == args.len) return error.Usage;
            format = args[i];
        } else if (op != .create) return error.Usage else if (eq(arg, "-d") or eq(arg, "--delete")) op = .delete else if (eq(arg, "-l") or eq(arg, "--list")) op = .list else if (eq(arg, "-g") or eq(arg, "--graft")) op = .graft else if (eq(arg, "--convert-graft-file")) op = .convert else return error.Usage;
    }
    const v = words.items;
    if (op == .create and v.len == 0) op = .list;
    if (format != null and op != .list) return error.Usage;
    switch (op) {
        .list => {
            if (cmd.force or v.len > 1) return error.Usage;
            try cmd.list(if (v.len == 0) "*" else v[0], format orelse "short");
        },
        .delete => {
            if (cmd.force or v.len == 0) return error.Usage;
            var failed = false;
            for (v) |name| cmd.delete(name) catch |err| {
                if (err != error.ReplaceFailed) return err;
                failed = true;
            };
            if (failed) return error.Rejected;
        },
        .graft => try cmd.apply(&.{try cmd.graft(v, false)}),
        .convert => {
            if (v.len != 0) return error.Usage;
            try cmd.convert();
        },
        .create => {
            if (v.len != 2) return error.Usage;
            const from = try cmd.target(v[0]);
            const to = try cmd.target(v[1]);
            if (!cmd.force) {
                const old = (try repo.readHeader(&from)).kind;
                const new = (try repo.readHeader(&to)).kind;
                if (old != new) return reject(c, "Objects must be of the same type.\n'{s}' points to a replaced object of type '{t}'\nwhile '{s}' points to a replacement object of type '{t}'.", .{ v[0], old, v[1], new });
            }
            try cmd.apply(&.{try cmd.update(from, to)});
        },
    }
}
