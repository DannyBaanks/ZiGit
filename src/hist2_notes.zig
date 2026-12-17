//! Notes live in ordinary trees. Preserve unrelated entries when rewriting
//! a notes tree and use a private in-memory index for serialization.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;
const Args = @import("cmd_hist2.zig").Args;
const Ctx = @import("main.zig").Ctx;
const ci = @import("cmd_index.zig");
const State = ci.State;
const Oid = @import("object.zig").Oid;
const refs = @import("refs.zig");
const merge = @import("merge.zig");
const hex = merge.hex;
const fmt = @import("checkout_branch.zig").fmt;
const hist = @import("history.zig");
const eq = hist.eq;
const starts = hist.starts;
const Alloc = mem.Allocator;
const Strings = std.ArrayList(Str);
const Index = @import("index.zig").Index;
const Config = @import("config.zig").Config;
const Buffer = std.Io.Writer.Allocating;
const default_ref = "refs/notes/commits";
const prefix = "refs/notes/";

fn fail(s: *State, comptime msg: Str, args: anytype) error{Refused} {
    s.ctx.err.print("error: " ++ msg ++ "\n", args) catch {};
    return error.Refused;
}
pub fn expand(a: Alloc, name: Str) !Str {
    if (starts(name, prefix)) return name;
    return mem.concat(a, u8, &.{ if (starts(name, "notes/")) @as(Str, "refs/") else prefix, name });
}
fn defaultName(ctx: *Ctx, cfg: *const Config) Str {
    return ctx.env.get("GIT_NOTES_REF") orelse cfg.get("core", "notesRef") orelse default_ref;
}
fn less(_: void, x: Str, y: Str) bool {
    return mem.lessThan(u8, x, y);
}
fn key(a: Alloc, path: Str, size: usize) !?Str {
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    var it = mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len % 2 != 0 or n + part.len > size) return null;
        for (part) |ch| if (!std.ascii.isHex(ch)) return null;
        @memcpy(buf[n..][0..part.len], part);
        n += part.len;
    }
    if (n != size) return null;
    return try std.ascii.allocLowerString(a, buf[0..n]);
}
pub const Notes = struct {
    name: Str,
    tip: ?Oid,
    map: std.StringHashMapUnmanaged(Oid) = .empty,
    extra: Index = .{},
    combined: std.AutoHashMapUnmanaged(Oid, Str) = .empty,
    fanout: bool = false,

    pub fn load(s: *State, name: Str) !Notes {
        var store = refs.Store{ .repo = s.repo };
        const tip = if (refs.valid(name, false, false)) (try store.follow(name)).value.oid else refs.resolve(s.repo, name, null) catch return s.fatal("invalid notes ref: {s}", .{name});
        return from(s, name, tip);
    }
    pub fn from(s: *State, name: Str, tip: ?Oid) !Notes {
        var notes = Notes{ .name = name, .tip = tip };
        const a = s.ctx.gpa;
        const tree = try merge.tree(s, tip);
        for (tree.entries.items) |entry| {
            if (try key(a, entry.path, s.repo.algo.hexLen())) |k| {
                var id = entry.oid;
                if (notes.map.get(k)) |other| {
                    if (!id.eql(other)) {
                        const data = try notes.contents(s, k);
                        const more = (try s.repo.readObject(&id)).data;
                        const joined = fmt(s, "{s}\n{s}", .{ data, more });
                        id = @import("object.zig").hash(s.repo.algo, .blob, joined);
                        try notes.combined.put(a, id, joined);
                    }
                }
                try notes.map.put(a, k, id);
                if (entry.path.len > k.len) notes.fanout = true;
            } else try notes.extra.put(a, entry);
        }
        return notes;
    }
    pub fn keys(n: *const Notes, a: Alloc) ![]Str {
        var sorted: Strings = .empty;
        var it = n.map.keyIterator();
        while (it.next()) |k| try sorted.append(a, k.*);
        mem.sort(Str, sorted.items, {}, less);
        return sorted.items;
    }
    pub fn contents(n: *const Notes, s: *State, k: Str) !Str {
        const id = n.map.get(k) orelse return "";
        if (n.combined.get(id)) |data| return data;
        const obj = try s.repo.readObject(&id);
        if (obj.kind != .blob) return error.NotBlob;
        return obj.data;
    }
    pub fn make(n: *Notes, s: *State, parents: []const Oid, message: Str) !Oid {
        var tmp = s.*;
        tmp.idx = n.extra;
        const sorted = try n.keys(s.ctx.gpa);
        // Split when every leading hexadecimal digit has branched.
        // Existing subtrees remain grouped until a bucket disappears.
        var counts: [16]usize = @splat(0);
        for (sorted) |k| counts[try std.fmt.charToDigit(k[0], 16)] += 1;
        const split = mem.min(usize, &counts) >= @as(usize, if (n.fanout) 1 else 2);
        for (sorted) |k| {
            const path = if (split) fmt(s, "{s}/{s}", .{ k[0..2], k[2..] }) else k;
            if (n.combined.get(n.map.get(k).?)) |data| _ = try s.repo.writeObject(.blob, data);
            try tmp.idx.put(s.ctx.gpa, .{ .path = path, .oid = n.map.get(k).?, .stat = .{ .mode = 0o100644 } });
        }
        return merge.make(&tmp, parents, null, message);
    }
    pub fn publish(n: *Notes, s: *State, id: Oid, message: Str) !void {
        var tx = try @import("cmd_refs.zig").transaction(s.ctx, s.repo, fmt(s, "notes: {s}", .{mem.sliceTo(message, '\n')}), false);
        defer tx.deinit();
        try tx.prepare(&.{.{ .name = n.name, .old = n.tip orelse .{ .algo = s.repo.algo }, .new = id }});
        try tx.commitAtomic();
    }
    fn save(n: *Notes, s: *State, cmd: Str) !void {
        const verb: Str = if (eq(cmd, "remove") or eq(cmd, "prune")) "removed" else "added";
        const message = fmt(s, "Notes {s} by 'git notes {s}'\n", .{ verb, cmd });
        const id = try n.make(s, if (n.tip) |tip| &.{tip} else &.{}, message);
        try n.publish(s, id, message);
    }
};

pub const Display = struct {
    enabled: ?bool = null,
    defaults: bool = false,
    requested: Strings = .empty,
    trees: std.ArrayList(Notes) = .empty,
    pretty: bool = false,
    pub fn option(d: *Display, a: Alloc, arg: Str) !bool {
        if (eq(arg, "--no-standard-notes") or eq(arg, "--standard-notes")) {
            d.enabled = true;
            d.defaults = eq(arg, "--standard-notes");
        } else if (eq(arg, "--no-notes") or eq(arg, "--no-show-notes")) {
            d.enabled = false;
            d.defaults = false;
            d.requested.clearRetainingCapacity();
        } else if (eq(arg, "--notes") or eq(arg, "--show-notes")) {
            d.enabled = true;
            d.defaults = true;
        } else if (starts(arg, "--notes=") or starts(arg, "--show-notes=")) {
            d.enabled = true;
            try d.requested.append(a, try expand(a, arg[mem.indexOfScalar(u8, arg, '=').? + 1 ..]));
        } else {
            if (eq(arg, "--oneline") or eq(arg, "--pretty") or starts(arg, "--pretty=") or starts(arg, "--format=")) d.pretty = true;
            return false;
        }
        return true;
    }
    fn add(d: *Display, s: *State, name: Str) !void {
        for (d.trees.items) |tree| if (eq(tree.name, name)) return;
        if (!refs.valid(name, false, false)) return;
        const n = try Notes.load(s, name);
        if (n.tip != null) try d.trees.append(s.ctx.gpa, n);
    }
    fn pattern(d: *Display, s: *State, store: *refs.Store, name: Str) !void {
        if (mem.indexOfAny(u8, name, "*?[") == null) return d.add(s, name);
        const re = try hist.glob(s.ctx.gpa, name);
        for (try store.list()) |ref| if (re.matches(ref.name)) try d.add(s, ref.name);
    }
    pub fn prepare(d: *Display, ctx: *Ctx, store: *refs.Store, cfg: Config, custom: bool) !void {
        if (!(d.enabled orelse (!d.pretty or custom))) return;
        var repo = store.repo.*;
        var s = State{ .ctx = ctx, .repo = &repo, .root = "", .prefix = "", .cfg = cfg };
        if (d.defaults or d.enabled == null) {
            try d.add(&s, defaultName(ctx, &cfg));
            if (ctx.env.get("GIT_NOTES_DISPLAY_REF")) |names| {
                var it = mem.tokenizeScalar(u8, names, ':');
                while (it.next()) |name| try d.pattern(&s, store, name);
            } else for (cfg.entries.items) |entry| {
                if (std.ascii.eqlIgnoreCase(entry.section, "notes") and std.ascii.eqlIgnoreCase(entry.key, "displayref")) {
                    if (entry.implicit) return s.fatal("missing value for notes.displayref", .{});
                    try d.pattern(&s, store, entry.value);
                }
            }
        }
        for (d.requested.items) |name| try d.pattern(&s, store, name);
    }
    pub fn write(d: *Display, store: *refs.Store, w: *std.Io.Writer, id: Oid, raw: bool, short: bool) !void {
        var buf: [64]u8 = undefined;
        var any = false;
        for (d.trees.items) |tree| {
            const item = tree.map.get(id.hex(&buf)) orelse continue;
            const data = tree.combined.get(item) orelse (try store.repo.readObject(&item)).data;
            if (raw) {
                try w.writeAll(data);
                if (data.len != 0 and data[data.len - 1] != '\n') try w.writeByte('\n');
                continue;
            }
            if (any or !short) try w.writeByte('\n');
            any = true;
            if (eq(tree.name, default_ref)) try w.writeAll("Notes:\n") else try w.print("Notes ({s}):\n", .{if (starts(tree.name, prefix)) tree.name[prefix.len..] else tree.name});
            for (try @import("diff.zig").split(store.repo.gpa, data)) |line| {
                try w.print("    {s}", .{line});
                if (line[line.len - 1] != '\n') try w.writeByte('\n');
            }
        }
        if (any and short) try w.writeByte('\n');
    }
};

fn resolve(s: *State, name: Str) !Oid {
    return refs.resolve(s.repo, name, s.ctx.err) catch return s.fatal("failed to resolve '{s}' as a valid ref.", .{name});
}
fn argument(args: Args, i: *usize) !Str {
    i.* += 1;
    if (i.* >= args.len) return error.Usage;
    return args[i.*];
}
fn editMessage(s: *State, data: Str) !Str {
    const ctx = s.ctx;
    const editor = ctx.env.get("GIT_EDITOR") orelse return s.fatal("please supply the note contents using either -m or -F option", .{});
    const path = fmt(s, "{s}/NOTES_EDITMSG", .{s.repo.path});
    var lock = try @import("index.zig").Lock.acquire(ctx.io, fmt(s, "{s}.lock", .{path}), path);
    defer lock.deinit(ctx.io);
    try lock.commit(ctx.io, data);
    defer s.repo.dir.deleteFile(ctx.io, "NOTES_EDITMSG") catch {};
    var child = try std.process.spawn(ctx.io, .{ .argv = &.{ "/bin/sh", "-c", fmt(s, "{s} \"$1\"", .{editor}), editor, path }, .environ_map = ctx.env });
    switch (try child.wait(ctx.io)) {
        .exited => |code| if (code != 0) return error.EditorFailed,
        else => return error.EditorFailed,
    }
    const msg = try s.repo.dir.readFileAlloc(ctx.io, "NOTES_EDITMSG", ctx.gpa, .unlimited);
    return @import("cmd_commit.zig").cleanup(ctx.gpa, msg, .strip, '#');
}

const Options = struct {
    force: bool = false,
    empty: bool = false,
    ignore: bool = false,
    stdin: bool = false,
    dry: bool = false,
    verbose: bool = false,
    strip: ?bool = null,
    editor: bool = false,
    separator: Str = "\n",
    objects: Strings = .empty,
    parts: Strings = .empty,
    fn parse(o: *Options, s: *State, args: Args) !void {
        const a = s.ctx.gpa;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eq(arg, "--")) {
                try o.objects.appendSlice(a, args[i + 1 ..]);
                break;
            }
            if (eq(arg, "--force") or eq(arg, "-f")) o.force = true else if (eq(arg, "--ignore-missing")) o.ignore = true else if (eq(arg, "--stdin")) o.stdin = true else if (eq(arg, "--dry-run") or eq(arg, "-n")) o.dry = true else if (eq(arg, "--verbose") or eq(arg, "-v")) o.verbose = true else if (eq(arg, "--allow-empty")) o.empty = true else if (eq(arg, "--stripspace")) o.strip = true else if (eq(arg, "--no-stripspace")) o.strip = false else if (eq(arg, "--no-separator")) o.separator = "" else if (eq(arg, "--separator")) o.separator = "\n" else if (starts(arg, "--separator=")) {
                const sep = arg[12..];
                o.separator = if (mem.endsWith(u8, sep, "\n")) sep else fmt(s, "{s}\n", .{sep});
            } else if (arg.len >= 2 and arg[0] == '-' and mem.indexOfScalar(u8, "mFCc", arg[1]) != null) {
                const v = if (arg.len == 2) try argument(args, &i) else arg[2..];
                const part = switch (arg[1]) {
                    'm' => v,
                    'F' => if (eq(v, "-")) s.ctx.readStdin() else try std.Io.Dir.cwd().readFileAlloc(s.ctx.io, v, a, .unlimited),
                    else => blk: {
                        const id = try resolve(s, v);
                        const obj = try s.repo.readObject(&id);
                        if (obj.kind != .blob) return s.fatal("Cannot read note data from non-blob object '{s}'.", .{v});
                        if (arg[1] == 'c') o.editor = true;
                        break :blk obj.data;
                    },
                };
                const clean = o.strip orelse (arg[1] == 'm' or arg[1] == 'F');
                try o.parts.append(a, if (clean) try @import("cmd_commit.zig").cleanup(a, part, .whitespace, '#') else part);
            } else if (starts(arg, "--message=")) try o.parts.append(a, try @import("cmd_commit.zig").cleanup(a, arg[10..], .whitespace, '#')) else if (starts(arg, "-")) return error.Usage else try o.objects.append(a, arg);
        }
    }
};
fn copy(n: *Notes, s: *State, src: Str, dst: Str, force: bool) !void {
    const from = hex(s, try resolve(s, src));
    const to = hex(s, try resolve(s, dst));
    if (n.map.contains(to)) {
        if (!force) return fail(s, "Cannot copy notes. Found existing notes for object {s}. Use '-f' to overwrite existing notes", .{to});
        try s.ctx.err.print("Overwriting existing notes for object {s}\n", .{to});
    }
    const id = n.map.get(from) orelse return fail(s, "missing notes on source object {s}. Cannot copy.", .{from});
    try n.map.put(s.ctx.gpa, to, id);
}
pub fn run(s: *State, args: Args) !void {
    const ctx = s.ctx;
    const a = ctx.gpa;
    var name = defaultName(ctx, &s.cfg);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (eq(args[i], "--ref")) name = try expand(a, try argument(args, &i)) else if (starts(args[i], "--ref=")) name = try expand(a, args[i][6..]) else break;
    }
    const cmd: Str = if (i == args.len) "list" else args[i];
    const tail = args[@min(args.len, i + 1)..];
    if (eq(cmd, "get-ref")) return ctx.out.print("{s}\n", .{name});
    if (!starts(name, prefix)) return s.fatal("refusing to {s} notes in {s} (outside of refs/notes/)", .{ cmd, name });
    const read = eq(cmd, "list") or eq(cmd, "show");
    if (!read and !refs.valid(name, false, false)) return s.fatal("invalid notes ref: {s}", .{name});
    var n = try Notes.load(s, name);
    if (eq(cmd, "merge")) return @import("hist2_notes_merge.zig").run(s, &n, tail);
    var o = Options{};
    try o.parse(s, tail);
    const names = o.objects.items;
    const target = if (names.len > 0) names[0] else "HEAD";
    if (read) {
        if (names.len > 1) return error.Usage;
        if (eq(cmd, "list") and names.len == 0) {
            for (try n.keys(a)) |k| try ctx.out.print("{s} {s}\n", .{ hex(s, n.map.get(k).?), k });
            return;
        }
        const k = hex(s, try resolve(s, target));
        const note = n.map.get(k) orelse return fail(s, "no note found for object {s}.", .{k});
        if (eq(cmd, "list")) return ctx.out.print("{s}\n", .{hex(s, note)});
        return ctx.out.writeAll(try n.contents(s, k));
    }
    if (eq(cmd, "prune")) {
        if (names.len != 0) return error.Usage;
        var changed = false;
        for (try n.keys(a)) |k| {
            const id = try Oid.parseHex(s.repo.algo, k);
            if (s.repo.hasObject(&id)) continue;
            if (o.verbose or o.dry) try ctx.out.print("{s}\n", .{k});
            changed = n.map.remove(k) or changed;
        }
        if (!changed or o.dry) return;
    } else if (eq(cmd, "remove")) {
        if (o.stdin) {
            var lines = mem.tokenizeScalar(u8, ctx.readStdin(), '\n');
            while (lines.next()) |line| try o.objects.append(a, line);
        } else if (names.len == 0) try o.objects.append(a, "HEAD");
        var failed = false;
        var changed = false;
        for (o.objects.items) |v| {
            const id = refs.resolve(s.repo, v, null) catch return fail(s, "Failed to resolve '{s}' as a valid ref.", .{v});
            if (n.map.remove(hex(s, id))) {
                changed = true;
                try ctx.err.print("Removing note for object {s}\n", .{v});
            } else {
                try ctx.err.print("Object {s} has no note\n", .{v});
                if (!o.ignore) failed = true;
            }
        }
        if (failed) return error.Refused;
        if (!changed) return;
    } else if (eq(cmd, "copy")) {
        if (o.stdin) {
            var lines = mem.tokenizeScalar(u8, ctx.readStdin(), '\n');
            while (lines.next()) |line| {
                var fields = mem.tokenizeScalar(u8, line, ' ');
                const src = fields.next() orelse return error.Usage;
                try copy(&n, s, src, fields.next() orelse return error.Usage, o.force);
            }
        } else {
            if (names.len == 0) return fail(s, "too few arguments", .{});
            if (names.len > 2) return fail(s, "too many arguments", .{});
            try copy(&n, s, target, if (names.len == 2) names[1] else "HEAD", o.force);
        }
    } else if (eq(cmd, "add") or eq(cmd, "append") or eq(cmd, "edit")) {
        if (names.len > 1) return error.Usage;
        const k = hex(s, try resolve(s, target));
        const prev = n.map.contains(k);
        const old = try n.contents(s, k);
        if (eq(cmd, "edit")) {
            if (o.parts.items.len == 0 or o.editor) return error.Usage;
            try ctx.err.writeAll("The -m/-F/-c/-C options have been deprecated for the 'edit' subcommand.\nPlease use 'git notes add -f -m/-F/-c/-C' instead.\n");
        }
        if (eq(cmd, "add") and prev) {
            if (!o.force and o.parts.items.len > 0) return fail(s, "Cannot add notes. Found existing notes for object {s}. Use '-f' to overwrite existing notes", .{k});
            if (o.force) try ctx.err.print("Overwriting existing notes for object {s}\n", .{k});
        }
        var msg: Str = try mem.join(a, o.separator, o.parts.items);
        if (o.editor or o.parts.items.len == 0 or (msg.len == 0 and !o.empty and ctx.env.get("GIT_EDITOR") != null)) {
            msg = try editMessage(s, if (msg.len == 0 and !eq(cmd, "append")) old else msg);
        }
        if (eq(cmd, "append") and prev) {
            msg = if (msg.len == 0) old else fmt(s, "{s}{s}{s}", .{ old, o.separator, msg });
        }
        if (msg.len == 0 and !o.empty) {
            try ctx.err.print("Removing note for object {s}\n", .{k});
            if (!n.map.remove(k)) return;
        } else try n.map.put(a, k, try s.repo.writeObject(.blob, msg));
    } else {
        try ctx.err.print("error: unknown subcommand: `{s}'\n", .{cmd});
        return error.Usage;
    }
    try n.save(s, cmd);
}
