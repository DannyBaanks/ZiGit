const std = @import("std");
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const refs = @import("refs.zig");
const log = @import("log.zig");
const obj = @import("object.zig");
const Oid = obj.Oid;
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const atoms = @import("plumbing_atoms.zig");
const format = @import("plumbing_format.zig");
const usage = "git for-each-ref [<options>] [<pattern>]";
const Names = std.ArrayList(Str);
const Ids = std.ArrayList(Oid);
const Reachable = std.AutoHashMapUnmanaged(Oid, void);

pub const Session = struct {
    ctx: *Ctx,
    s: refs.Store,
    cfg: @import("config.zig").Config,
    head: Str,
    quote: format.Quote = .none,
    color: bool = false,
    mailmap: ?Str = null,
    reach: std.AutoHashMapUnmanaged(Oid, Reachable) = .empty,

    pub fn ancestors(q: *Session, id: Oid) !Reachable {
        if (q.reach.get(id)) |set| return set;
        var walk = log.Walker{ .repo = q.s.repo };
        try walk.include(id);
        var set: Reachable = .empty;
        for (try walk.walk(.{})) |rec| try set.put(q.ctx.gpa, rec.oid, {});
        try q.reach.put(q.ctx.gpa, id, set);
        return set;
    }
    pub fn counts(q: *Session, a: Oid, b: Oid) ![2]usize {
        const left = try q.ancestors(a);
        const right = try q.ancestors(b);
        var common: usize = 0;
        var it = left.keyIterator();
        while (it.next()) |id| if (right.contains(id.*)) {
            common += 1;
        };
        return .{ left.count() - common, right.count() - common };
    }
};

const Filters = struct {
    points: Ids = .empty,
    merged: Ids = .empty,
    unmerged: Ids = .empty,
    contains: Ids = .empty,
    excludes: Ids = .empty,

    fn matches(f: Filters, q: *Session, raw: Oid) !bool {
        const r = q.s.repo;
        if (f.points.items.len != 0) {
            var id = raw;
            for (0..64) |_| {
                for (f.points.items) |point| if (point.eql(id)) return f.matchesWithoutPoints(q, raw);
                const tag = try r.readObject(&id);
                if (tag.kind != .tag) return false;
                id = try Oid.parseHex(r.algo, atoms.header(tag.data, "object"));
            } else return false;
        }
        return f.matchesWithoutPoints(q, raw);
    }
    fn matchesWithoutPoints(f: Filters, q: *Session, raw: Oid) !bool {
        const r = q.s.repo;
        if (f.merged.items.len + f.unmerged.items.len + f.contains.items.len + f.excludes.items.len == 0) return true;
        const id = refs.peel(r, raw, .commit) catch return false;
        for (f.unmerged.items) |base| if ((try q.ancestors(base)).contains(id)) return false;
        if (f.merged.items.len != 0) {
            for (f.merged.items) |base| {
                if ((try q.ancestors(base)).contains(id)) break;
            } else return false;
        }
        if (f.excludes.items.len + f.contains.items.len != 0) {
            const history = try q.ancestors(id);
            for (f.excludes.items) |base| if (history.contains(base)) return false;
            for (f.contains.items) |base| if (history.contains(base)) return true;
            return f.contains.items.len == 0;
        }
        return true;
    }
};

pub fn versionOrder(a: Str, b: Str) std.math.Order {
    var i: usize = 0;
    while (i < a.len and i < b.len) : (i += 1) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[i])) {
            var j = i;
            var k = i;
            while (j < a.len and std.ascii.isDigit(a[j])) j += 1;
            while (k < b.len and std.ascii.isDigit(b[k])) k += 1;
            if (a[i] == '0' or b[i] == '0') {
                const cmp = mem.order(u8, a[i..j], b[i..k]);
                if (cmp != .eq) return cmp;
            }
            if (j != k) return std.math.order(j, k);
            const cmp = mem.order(u8, a[i..j], b[i..k]);
            if (cmp != .eq) return cmp;
            i = j - 1;
        } else if (a[i] != b[i]) return std.math.order(a[i], b[i]);
    }
    return std.math.order(a.len, b.len);
}

const Sort = struct {
    atom: Str,
    reverse: bool,
    version: bool,
    numeric: bool,
};
const Row = struct {
    ref: refs.Ref,
    values: []Str,

    fn less(keys: []const Sort, a: Row, b: Row) bool {
        var i = keys.len;
        while (i > 0) {
            i -= 1;
            const k = keys[i];
            const x = a.values[i];
            const y = b.values[i];
            const cmp = if (k.version) versionOrder(x, y) else if (k.numeric) std.math.order(std.fmt.parseInt(u64, x, 10) catch 0, std.fmt.parseInt(u64, y, 10) catch 0) else mem.order(u8, x, y);
            if (cmp != .eq) return (cmp == .lt) != k.reverse;
        }
        return mem.lessThan(u8, a.ref.name, b.ref.name);
    }
};

fn match(a: mem.Allocator, name: Str, patterns: Names) !bool {
    for (patterns.items) |pat| if (try @import("cmd_refs.zig").matchesRef(a, name, pat)) return true;
    return false;
}

pub fn run(ctx: *Ctx, args: Args) !void {
    var repo = ctx.openRepo();
    defer repo.deinit();
    const a = ctx.gpa;
    var s = refs.Store{ .repo = &repo };
    var q = Session{ .ctx = ctx, .s = s, .cfg = try @import("cmd_config.zig").read(ctx, &repo), .head = (try s.follow("HEAD")).name };
    var patterns: Names = .empty;
    var except: Names = .empty;
    var keys: std.ArrayList(Sort) = .empty;
    var filters = Filters{};
    var stdin = false;
    var fold = false;
    var omit = false;
    var count: usize = 0;
    var fmt: Str = "%(objectname) %(objecttype)\t%(refname)";
    var options = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const v = args[i];
        const key = mem.sliceTo(v, '=');
        if (!options or !starts(v, "-")) {
            try patterns.append(a, v);
            continue;
        }
        if (eq(v, "--")) {
            options = false;
            continue;
        }
        if (eq(v, "--stdin")) {
            stdin = true;
            continue;
        }
        if (eq(v, "--ignore-case")) {
            fold = true;
            continue;
        }
        if (eq(v, "--omit-empty")) {
            omit = true;
            continue;
        }
        if (eq(v, "--no-sort")) {
            keys.clearRetainingCapacity();
            continue;
        }
        if (eq(v, "-s") or (starts(v, "--") and std.meta.stringToEnum(format.Quote, v[2..]) != null)) {
            if (q.quote != .none) {
                try ctx.err.writeAll("error: more than one quoting style\n");
                ctx.exit(129);
            }
            q.quote = if (eq(v, "-s")) .shell else std.meta.stringToEnum(format.Quote, v[2..]).?;
            continue;
        }
        if (eq(key, "--color") or eq(v, "--no-color")) {
            q.color = eq(v, "--color") or eq(v, "--color=always") or (eq(v, "--color=auto") and try std.Io.File.stdout().isTty(ctx.io));
            continue;
        }
        const merged = eq(key, "--merged") or eq(key, "--no-merged");
        const contains = eq(key, "--contains") or eq(key, "--no-contains");
        const value: Str = if (v.len > key.len) v[key.len + 1 ..] else if ((merged or contains) and (i + 1 == args.len or starts(args[i + 1], "-"))) "HEAD" else blk: {
            i += 1;
            if (i == args.len) ctx.usage(usage);
            break :blk args[i];
        };
        if (eq(key, "--format")) fmt = value else if (eq(key, "--exclude")) try except.append(a, value) else if (eq(key, "--count")) count = std.fmt.parseInt(usize, value, 10) catch ctx.usage(usage) else if (eq(key, "--sort")) {
            const reverse = starts(value, "-");
            var atom = if (reverse) value[1..] else value;
            const version = starts(atom, "version:") or starts(atom, "v:");
            if (version) atom = atom[(mem.indexOfScalar(u8, atom, ':').? + 1)..];
            const field = mem.trimStart(u8, atom, "*");
            const numeric = mem.endsWith(u8, field, "date") or starts(field, "objectsize") or eq(field, "numparent") or eq(field, "raw:size") or eq(field, "contents:size");
            try keys.append(a, .{ .atom = atom, .reverse = reverse, .version = version, .numeric = numeric });
        } else if (eq(key, "--points-at")) try filters.points.append(a, refs.resolve(&repo, value, null) catch ctx.die("malformed object name {s}", .{value})) else if (merged or contains) {
            const id = @import("merge_base.zig").resolve(&repo, value) catch ctx.die("malformed object name {s}", .{value});
            const dest = if (eq(key, "--merged")) &filters.merged else if (merged) &filters.unmerged else if (eq(key, "--contains")) &filters.contains else &filters.excludes;
            try dest.append(a, id);
        } else ctx.usage(usage);
    }
    if (stdin) {
        if (patterns.items.len != 0) ctx.die("unknown arguments supplied with --stdin", .{});
        var it = mem.tokenizeScalar(u8, ctx.readStdin(), '\n');
        while (it.next()) |line| try patterns.append(a, line);
    }
    if (fold) {
        for (patterns.items) |*pat| pat.* = try std.ascii.allocLowerString(a, pat.*);
        for (except.items) |*pat| pat.* = try std.ascii.allocLowerString(a, pat.*);
        if (keys.items.len == 0) try keys.append(a, .{ .atom = "refname", .reverse = false, .version = false, .numeric = false });
    }
    const template = try format.parse(&q, fmt);
    for (keys.items) |key| try atoms.validate(&q, key.atom);
    var rows: std.ArrayList(Row) = .empty;
    for (try q.s.list()) |ref| {
        if (ref.value.oid.?.eql(.{ .algo = repo.algo })) {
            try ctx.err.print("warning: ignoring broken ref {s}\n", .{ref.name});
            continue;
        }
        const name = if (fold) try std.ascii.allocLowerString(a, ref.name) else ref.name;
        if (patterns.items.len != 0 and !try match(a, name, patterns)) continue;
        if (try match(a, name, except) or !try filters.matches(&q, ref.value.oid.?)) continue;
        const values = try a.alloc(Str, keys.items.len);
        var item = atoms.Item{ .q = &q, .ref = ref };
        for (keys.items, values) |key, *value| {
            const raw = try item.get(key.atom, true);
            value.* = if (fold) try std.ascii.allocLowerString(a, raw) else raw;
        }
        try rows.append(a, .{ .ref = ref, .values = values });
    }
    if (keys.items.len != 0) mem.sortUnstable(Row, rows.items, @as([]const Sort, keys.items), Row.less);
    for (rows.items, 0..) |row, j| {
        if (count != 0 and j >= count) break;
        var item = atoms.Item{ .q = &q, .ref = row.ref };
        const text = try format.render(&item, template);
        if (omit and text.len == 0) continue;
        try ctx.out.print("{s}\n", .{text});
    }
}
