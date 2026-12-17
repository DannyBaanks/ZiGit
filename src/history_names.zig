//! Nearest names in the commit graph. Describe counts a set difference,
//! name-rev follows parent edges and retains a revision expression.
const std = @import("std");
const mem = std.mem;
const refs = @import("refs.zig");
const log = @import("log.zig");
const hist = @import("history.zig");
const eq = hist.eq;
const starts = hist.starts;
const Ctx = @import("main.zig").Ctx;
const Oid = @import("object.zig").Oid;
const Regex = @import("config_regex.zig").Regex;
const Str = []const u8;
const Args = []const [:0]const u8;
const Name = struct {
    id: Oid,
    label: Str,
    priority: u8,
    time: u64 = 0,
    mismatch: ?Str = null,
};
pub const Opt = struct {
    allow_empty: bool = false,
    all: bool = false,
    tags: bool = false,
    always: bool = false,
    long: bool = false,
    exact: bool = false,
    first: bool = false,
    contains: bool = false,
    short: bool = false,
    stdin: bool = false,
    width: usize = 7,
    dirty: ?Str = null,
    patterns: std.ArrayList(Regex) = .empty,
    exclude: std.ArrayList(Regex) = .empty,

    fn matches(o: Opt, name: Str) bool {
        for (o.exclude.items) |re| if (re.matches(name)) return false;
        for (o.patterns.items) |re| if (re.matches(name)) return true;
        return o.patterns.items.len == 0;
    }
};

pub fn candidates(s: *refs.Store, o: Opt, naming: bool) ![]Name {
    const r = s.repo;
    var names: std.ArrayList(Name) = .empty;
    for (try s.list()) |ref| {
        const tag = starts(ref.name, "refs/tags/");
        if (!tag and !o.all and (!naming or o.tags)) continue;
        if (naming and o.tags and !tag) continue;
        if (!tag and (o.patterns.items.len != 0 or o.exclude.items.len != 0) and !starts(ref.name, "refs/heads/") and !starts(ref.name, "refs/remotes/")) continue;
        const name = if (tag) ref.name[10..] else if (starts(ref.name, "refs/heads/")) ref.name[11..] else if (starts(ref.name, "refs/remotes/")) ref.name[13..] else ref.name;
        if (!o.matches(name)) continue;
        const raw = ref.value.oid orelse continue;
        const id = refs.peel(r, raw, .commit) catch continue;
        const annotated = tag and !raw.eql(id);
        var item = Name{ .id = id, .priority = if (annotated) 2 else if (tag) 1 else 0, .label = if (naming) (if (tag and !(o.short and o.tags)) ref.name[5..] else name) else if (o.all) ref.name[5..] else name };
        if (annotated) {
            const obj = try r.readObject(&raw);
            if (@import("history_tag.zig").tagger(obj.data)) |who| item.time = std.fmt.parseInt(u64, mem.sliceTo(who.date, ' '), 10) catch 0;
            if (!naming and !o.all) if (mem.indexOf(u8, obj.data, "\ntag ")) |i| {
                const original = mem.sliceTo(obj.data[i + 5 ..], '\n');
                if (!eq(name, original)) {
                    item.mismatch = name;
                    item.label = original;
                }
            };
        }
        try names.append(r.gpa, item);
    }
    return names.items;
}

pub fn describe(ctx: *Ctx, s: *refs.Store, o: Opt, names: []Name, id: Oid) !void {
    const r = s.repo;
    var walk = log.Walker{ .repo = r };
    try walk.include(id);
    const records = try walk.walk(.{ .first_parent = o.first, .limit = if (o.exact) 1 else std.math.maxInt(usize) });
    var best: ?Name = null;
    var distance: usize = std.math.maxInt(usize);
    var light = false;
    for (records, 0..) |rec, i| {
        var candidate: ?Name = null;
        for (names) |item| {
            if (!item.id.eql(rec.oid)) continue;
            if (!o.all and !o.tags and item.priority < 2) {
                light = true;
                continue;
            }
            if (candidate == null or item.priority > candidate.?.priority or (item.priority == 2 and item.time > candidate.?.time)) candidate = item;
        }
        const item = candidate orelse continue;
        var depth = i;
        if (!o.first and i != 0) {
            var range = log.Walker{ .repo = r };
            try range.exclude(item.id);
            try range.include(id);
            depth = (try range.walk(.{})).len;
        }
        if (depth < distance) {
            distance = depth;
            best = item;
        }
        if (depth == 0) break;
    }
    var buf: [64]u8 = undefined;
    const width = if (o.width == 0) 7 else o.width;
    if (best) |item| {
        if (item.mismatch) |old| try ctx.err.print("warning: tag '{s}' is externally known as '{s}'\n", .{ old, item.label });
        try ctx.out.writeAll(item.label);
        if (o.long or (distance > 0 and o.width != 0) or item.mismatch != null) try ctx.out.print("-{d}-g{s}", .{ distance, refs.abbrev(r, id, width, &buf) });
    } else if (o.always) {
        try ctx.out.writeAll(refs.abbrev(r, id, width, &buf));
    } else if (o.allow_empty) {
        return;
    } else if (names.len == 0) {
        ctx.die("No names found, cannot describe anything.", .{});
    } else if (o.exact) {
        ctx.die("no tag exactly matches '{s}'", .{id.hex(&buf)});
    } else if (light) {
        ctx.die("No annotated tags can describe '{s}'.\nHowever, there were unannotated tags: try --tags.", .{id.hex(&buf)});
    } else ctx.die("No tags can describe '{s}'.\nTry --always, or create some tags.", .{id.hex(&buf)});
    if (o.dirty) |mark| {
        var out: std.Io.Writer.Allocating = .init(ctx.gpa);
        var sub = ctx.*;
        sub.out = &out.writer;
        @import("cmd_diff.zig").run(&sub, "diff-index", &.{ "--name-only", "HEAD", "--" });
        if (out.written().len != 0) try ctx.out.writeAll(mark);
    }
    try ctx.out.writeByte('\n');
}

const Path = struct {
    id: Oid,
    base: Str,
    generation: usize = 0,
    cost: usize = 0,
    annotated: bool = false,
    fn render(p: Path, s: *refs.Store) Str {
        if (p.generation > 0) return s.fmt("{s}~{d}", .{ p.base, p.generation });
        return if (p.annotated) s.fmt("{s}^0", .{p.base}) else p.base;
    }
};
const Map = std.AutoHashMapUnmanaged(Oid, Path);
fn paths(s: *refs.Store, names: []Name) !Map {
    const r = s.repo;
    var queue: std.ArrayList(Path) = .empty;
    var map: Map = .empty;
    for (names) |name| try queue.append(r.gpa, .{ .id = name.id, .base = name.label, .annotated = name.priority == 2 });
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const p = queue.items[i];
        if (map.get(p.id)) |old| if (old.cost <= p.cost) continue;
        try map.put(r.gpa, p.id, p);
        const rec = try log.Record.read(r, p.id);
        for (rec.parents, 1..) |parent, j| {
            try queue.append(r.gpa, .{ .id = parent, .base = if (j == 1) p.base else s.fmt("{s}^{d}", .{ (Path{ .id = p.id, .base = p.base, .generation = p.generation }).render(s), j }), .generation = if (j == 1) p.generation + 1 else 0, .cost = p.cost + if (j == 1) @as(usize, 1) else 65535 });
        }
    }
    return map;
}

pub fn run(ctx: *Ctx, args: Args, naming: bool) !void {
    var r = ctx.openRepo();
    var s = refs.Store{ .repo = &r };
    var o = Opt{};
    var revisions: std.ArrayList(Str) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const v = args[i];
        if (eq(v, "--tags")) {
            o.tags = true;
            continue;
        }
        if (eq(v, "--all")) {
            o.all = true;
            continue;
        }
        if (eq(v, "--always")) {
            o.always = true;
            continue;
        }
        if (eq(v, "--long") or eq(v, "--no-long")) {
            o.long = eq(v, "--long");
            continue;
        }
        if (eq(v, "--first-parent")) {
            o.first = true;
            continue;
        }
        if (eq(v, "--contains")) {
            o.contains = true;
            continue;
        }
        if (eq(v, "--name-only")) {
            o.short = true;
            continue;
        }
        if (eq(v, "--annotate-stdin") or eq(v, "--stdin")) {
            o.stdin = true;
            continue;
        }
        if (eq(v, "--exact-match") or eq(v, "--candidates=0")) {
            o.exact = true;
            continue;
        }
        if (eq(v, "--no-exact-match")) {
            o.exact = false;
            continue;
        }
        if (eq(v, "--dirty") or starts(v, "--dirty=")) {
            o.dirty = if (v.len == 7) "-dirty" else v[8..];
            continue;
        }
        if (starts(v, "--abbrev=")) {
            o.width = try std.fmt.parseInt(usize, v[9..], 10);
            continue;
        }
        if (eq(v, "--no-match")) {
            o.patterns.clearRetainingCapacity();
            continue;
        }
        if (eq(v, "--no-exclude")) {
            o.exclude.clearRetainingCapacity();
            continue;
        }
        if (eq(v, "--match") or starts(v, "--match=") or eq(v, "--exclude") or starts(v, "--exclude=")) {
            const pat = if (mem.indexOfScalar(u8, v, '=')) |at| v[at + 1 ..] else blk: {
                i += 1;
                if (i >= args.len) ctx.usage("git describe");
                break :blk args[i];
            };
            const list = if (starts(v, "--match")) &o.patterns else &o.exclude;
            try list.append(ctx.gpa, try hist.glob(ctx.gpa, pat));
            continue;
        }
        if (starts(v, "-")) ctx.usage("git describe");
        try revisions.append(ctx.gpa, v);
    }
    if (o.dirty != null and revisions.items.len > 0) ctx.die("option '--dirty' and commit-ishes cannot be used together", .{});
    if (o.long and o.width == 0) ctx.die("options '--long' and '--abbrev=0' cannot be used together", .{});
    if (o.contains) {
        o.short = true;
        o.tags = !o.all;
    }
    const reverse = naming or o.contains;
    const names = try candidates(&s, o, reverse);
    const map = if (reverse) try paths(&s, names) else Map{};
    if (naming and o.all) {
        var it = map.iterator();
        while (it.next()) |entry| {
            var buf: [64]u8 = undefined;
            if (!o.short) try ctx.out.print("{s} ", .{entry.key_ptr.hex(&buf)});
            try ctx.out.print("{s}\n", .{entry.value_ptr.render(&s)});
        }
        return;
    }
    if (o.stdin) {
        const text = ctx.readStdin();
        const width = r.algo.hexLen();
        var j: usize = 0;
        while (j < text.len) {
            const start = j;
            while (j < text.len and std.ascii.isHex(text[j])) j += 1;
            if (j - start == width) {
                const id = try Oid.parseHex(r.algo, text[start..j]);
                if (map.get(id)) |path| {
                    if (o.short) try ctx.out.writeAll(path.render(&s)) else try ctx.out.print("{s} ({s})", .{ text[start..j], path.render(&s) });
                    continue;
                }
            }
            if (start == j) j += 1;
            try ctx.out.writeAll(text[start..j]);
        }
        return;
    }
    if (revisions.items.len == 0) try revisions.append(ctx.gpa, "HEAD");
    for (revisions.items) |v| {
        const raw = refs.resolve(&r, v, null) catch ctx.die("Not a valid object name {s}", .{v});
        const id = try refs.peel(&r, raw, .commit);
        if (!reverse) {
            try describe(ctx, &s, o, names, id);
            continue;
        }
        if (!o.short) try ctx.out.print("{s} ", .{v});
        var buf: [64]u8 = undefined;
        if (naming and !raw.eql(id)) {
            for (try s.list()) |ref| {
                const oid = ref.value.oid orelse continue;
                if (oid.eql(raw) and starts(ref.name, "refs/tags/")) {
                    try ctx.out.print("{s}\n", .{if (o.short and o.tags) ref.name[10..] else ref.name[5..]});
                    break;
                }
            }
            continue;
        }
        const label = if (map.get(id)) |path| path.render(&s) else if (o.always) refs.abbrev(&r, id, 7, &buf) else if (o.contains) ctx.die("cannot describe '{s}'", .{id.hex(&buf)}) else "undefined";
        try ctx.out.print("{s}\n", .{label});
    }
}
