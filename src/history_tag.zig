const std = @import("std");
const mem = std.mem;
const hist = @import("history.zig");
const eq = hist.eq;
const starts = hist.starts;
const refs = @import("refs.zig");
const log = @import("log.zig");
const Ctx = @import("main.zig").Ctx;
const Oid = @import("object.zig").Oid;
const Str = []const u8;
const Args = []const [:0]const u8;

pub fn body(data: Str) Str {
    const i = mem.indexOf(u8, data, "\n\n") orelse return "";
    return data[i + 2 ..];
}
pub fn tagger(data: Str) ?@import("commit.zig").Ident {
    const i = mem.indexOf(u8, data, "\ntagger ") orelse return null;
    return log.identity(mem.sliceTo(data[i + 8 ..], '\n')) catch null;
}
pub fn input(ctx: *Ctx, file: Str) !Str {
    if (!eq(file, "-")) return std.Io.Dir.cwd().readFileAlloc(ctx.io, file, ctx.gpa, .unlimited);
    var buf: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(ctx.io, &buf);
    return reader.interface.allocRemaining(ctx.gpa, .unlimited);
}

const Item = struct { name: Str, date: u64 = 0, msg: Str = "" };
const Sort = struct {
    reverse: bool = false,
    key: Str = "refname",
    fn less(s: Sort, a: Item, b: Item) bool {
        if (eq(s.key, "creatordate") and a.date != b.date) return (a.date < b.date) != s.reverse;
        const order = if (eq(s.key, "version:refname") or eq(s.key, "v:refname")) version(a.name, b.name) else mem.order(u8, a.name, b.name);
        return order == if (s.reverse) std.math.Order.gt else std.math.Order.lt;
    }
    fn version(a: Str, b: Str) std.math.Order {
        var i: usize = 0;
        while (i < @min(a.len, b.len)) {
            if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[i])) {
                var j = i;
                var k = i;
                while (j < a.len and std.ascii.isDigit(a[j])) j += 1;
                while (k < b.len and std.ascii.isDigit(b[k])) k += 1;
                if (j != k and a[i] != '0' and b[i] != '0') return std.math.order(j, k);
                const o = mem.order(u8, a[i..j], b[i..k]);
                if (o != .eq) return o;
                i = j;
            } else {
                if (a[i] != b[i]) return std.math.order(a[i], b[i]);
                i += 1;
            }
        }
        return std.math.order(a.len, b.len);
    }
};
fn publish(ctx: *Ctx, s: *refs.Store, name: Str, old: ?Oid, new: ?Oid, force_log: bool, msg: Str) !void {
    const zero = Oid{ .algo = s.repo.algo };
    var tx = try @import("cmd_refs.zig").transaction(ctx, s.repo, msg, force_log);
    defer tx.deinit();
    tx.pack_on_delete = new == null;
    try tx.prepare(&.{.{ .name = name, .old = old orelse zero, .new = new orelse zero, .no_deref = true }});
    try tx.commitAtomic();
}

pub fn run(ctx: *Ctx, args: Args) !void {
    var r = ctx.openRepo();
    var s = refs.Store{ .repo = &r };
    const a = ctx.gpa;
    var pos: std.ArrayList(Str) = .empty;
    var msg: std.Io.Writer.Allocating = .init(a);
    var file: ?Str = null;
    var list = false;
    var del = false;
    var key: ?Str = null;
    var no_sign = false;
    var annotate = false;
    var force = false;
    var reflog = false;
    var lines: usize = 0;
    var points: std.ArrayList(Oid) = .empty;
    var without: ?Oid = null;
    var contains: ?Oid = null;
    var sort = Sort{};
    var cleanup: Str = "strip";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const v = args[i];
        if (eq(v, "--")) {
            for (args[i + 1 ..]) |arg| try pos.append(a, arg);
            break;
        }
        if (eq(v, "-l") or eq(v, "--list")) {
            list = true;
            continue;
        }
        if (eq(v, "-d") or eq(v, "--delete")) {
            del = true;
            continue;
        }
        if (eq(v, "-s") or eq(v, "--sign") or eq(v, "-sm")) {
            key = "";
            no_sign = false;
            annotate = true;
            if (!eq(v, "-sm")) continue;
        }
        if (eq(v, "--no-sign")) {
            no_sign = true;
            continue;
        }
        if (starts(v, "-u") or eq(v, "--local-user") or starts(v, "--local-user=")) {
            key = if (starts(v, "--local-user=")) v[13..] else if (starts(v, "-u") and v.len > 2) v[2..] else blk: {
                i += 1;
                if (i == args.len) ctx.usage("git tag");
                break :blk args[i];
            };
            no_sign = false;
            annotate = true;
            continue;
        }
        if (eq(v, "-a") or eq(v, "--annotate")) {
            annotate = true;
            continue;
        }
        if (eq(v, "-f") or eq(v, "--force")) {
            force = true;
            continue;
        }
        if (eq(v, "--create-reflog")) {
            reflog = true;
            continue;
        }
        if (starts(v, "--cleanup=")) {
            cleanup = v[10..];
            continue;
        }
        if (starts(v, "--sort=")) {
            sort.reverse = starts(v[7..], "-");
            sort.key = v[7 + @as(usize, @intFromBool(sort.reverse)) ..];
            continue;
        }
        if (starts(v, "-n")) {
            list = true;
            lines = if (v.len == 2) 1 else try std.fmt.parseInt(usize, v[2..], 10);
            continue;
        }
        if (starts(v, "--points-at") or starts(v, "--contains") or starts(v, "--no-contains") or eq(v, "--with") or eq(v, "--without")) {
            list = true;
            const name: Str = if (mem.indexOfScalar(u8, v, '=')) |at| v[at + 1 ..] else if (i + 1 < args.len and !starts(args[i + 1], "-")) blk: {
                i += 1;
                break :blk args[i];
            } else "HEAD";
            const id = refs.resolve(&r, name, null) catch ctx.die("malformed object name {s}", .{name});
            if (starts(v, "--points-at")) {
                try points.append(a, id);
            } else if (starts(v, "--no-contains") or eq(v, "--without")) {
                without = try refs.peel(&r, id, .commit);
            } else contains = try refs.peel(&r, id, .commit);
            continue;
        }
        if (starts(v, "-m") or starts(v, "-F") or eq(v, "-sm") or eq(v, "-am") or eq(v, "-fm") or eq(v, "-fa") or eq(v, "--message") or starts(v, "--message=") or eq(v, "--file") or starts(v, "--file=")) {
            annotate = true;
            if (starts(v, "-f")) force = true;
            if (eq(v, "-fa")) continue;
            const text = if (mem.indexOfScalar(u8, v, '=')) |at| (if (starts(v, "--")) v[at + 1 ..] else v[2..]) else if (v.len > 2 and (starts(v, "-m") or starts(v, "-F"))) v[2..] else blk: {
                i += 1;
                if (i >= args.len) ctx.usage("git tag");
                break :blk args[i];
            };
            if (starts(v, "-F") or starts(v, "--file")) {
                file = text;
            } else {
                if (msg.written().len != 0) try msg.writer.writeByte('\n');
                try msg.writer.writeAll(text);
                if (!mem.endsWith(u8, text, "\n")) try msg.writer.writeByte('\n');
            }
            continue;
        }
        if (starts(v, "-")) ctx.usage("git tag");
        try pos.append(a, v);
    }
    const names = pos.items;
    if (del and names.len == 0 and !list) return;
    if (list or names.len == 0) {
        if (del or force or annotate) ctx.usage("git tag");
        var items: std.ArrayList(Item) = .empty;
        var patterns: std.ArrayList(@import("config_regex.zig").Regex) = .empty;
        for (names) |name| try patterns.append(a, try hist.glob(a, name));
        const all = try s.list();
        // Mark both predicates in one pass, parents before children. The
        // number of walks is independent of the number of candidate tags.
        var marks: std.AutoHashMapUnmanaged(Oid, u8) = .empty;
        if (contains != null or without != null) {
            var walk = log.Walker{ .repo = &r };
            for (all) |ref| {
                if (!starts(ref.name, "refs/tags/")) continue;
                try walk.include(refs.peel(&r, ref.value.oid orelse continue, .commit) catch continue);
            }
            for (try walk.walk(.{ .order = .date, .reverse = true })) |rec| {
                var bits: u8 = 0;
                if (contains) |id| {
                    if (rec.oid.eql(id)) bits |= 1;
                }
                if (without) |id| {
                    if (rec.oid.eql(id)) bits |= 2;
                }
                for (rec.parents) |parent| bits |= marks.get(parent) orelse 0;
                if (bits != 0) try marks.put(a, rec.oid, bits);
            }
        }
        for (all) |ref| {
            if (!starts(ref.name, "refs/tags/")) continue;
            const name = ref.name[10..];
            if (patterns.items.len > 0) {
                for (patterns.items) |re| {
                    if (re.matches(name)) break;
                } else continue;
            }
            const id = ref.value.oid orelse continue;
            if (points.items.len != 0) {
                const peeled = try refs.peel(&r, id, null);
                for (points.items) |p| {
                    if (p.eql(id) or p.eql(peeled)) break;
                } else continue;
            }
            if (contains != null or without != null) {
                const tip = refs.peel(&r, id, .commit) catch continue;
                const bits = marks.get(tip) orelse 0;
                if ((contains != null and bits & 1 == 0) or bits & 2 != 0) continue;
            }
            var item = Item{ .name = name };
            if (lines > 0 or eq(sort.key, "creatordate")) {
                const obj = try r.readObject(&id);
                if (obj.kind == .commit or obj.kind == .tag) item.msg = body(obj.data);
                if (obj.kind == .commit) item.date = (try log.Record.read(&r, id)).time;
                if (obj.kind == .tag) if (tagger(obj.data)) |who| {
                    item.date = try std.fmt.parseInt(u64, mem.sliceTo(who.date, ' '), 10);
                };
            }
            try items.append(a, item);
        }
        mem.sortUnstable(Item, items.items, sort, Sort.less);
        for (items.items) |item| {
            if (lines == 0) {
                try ctx.out.print("{s}\n", .{item.name});
                continue;
            }
            try ctx.out.print("{s:<15} ", .{item.name});
            var it = mem.splitScalar(u8, mem.trimEnd(u8, item.msg, "\n"), '\n');
            for (0..lines) |j| {
                const line = it.next() orelse break;
                if (j != 0) try ctx.out.writeAll("    ");
                try ctx.out.print("{s}\n", .{line});
            }
        }
        return;
    }
    if (lines != 0 or (del and (annotate or force)) or (!del and names.len > 2)) ctx.usage("git tag");
    var failed = false;
    for (names) |name| {
        const full = s.fmt("refs/tags/{s}", .{name});
        if (!refs.valid(full, false, false) or starts(name, "-")) ctx.die("'{s}' is not a valid tag name.", .{name});
        const old = (try s.raw(full)).oid;
        var buf: [64]u8 = undefined;
        if (del) {
            if (old) |id| {
                try publish(ctx, &s, full, id, null, false, "");
                try ctx.out.print("Deleted tag '{s}' (was {s})\n", .{ name, refs.abbrev(&r, id, 7, &buf) });
            } else {
                try ctx.err.print("error: tag '{s}' not found.\n", .{name});
                failed = true;
            }
            continue;
        }
        if (old != null and !force) ctx.die("tag '{s}' already exists", .{name});
        const rev = if (names.len == 2) names[1] else "HEAD";
        const id = refs.resolve(&r, rev, null) catch ctx.die("Failed to resolve '{s}' as a valid ref.", .{rev});
        const obj = r.readObject(&id) catch ctx.die("bad object type.", .{});
        var target = id;
        const cfg = try @import("cmd_config.zig").read(ctx, &r);
        if (annotate or (!no_sign and refs.boolean(cfg.get("tag", "gpgSign"), false))) {
            if (file != null and msg.written().len > 0) ctx.die("options '-F' and '-m' cannot be used together", .{});
            if (file == null and msg.written().len == 0) ctx.die("no tag message supplied", .{});
            const raw = if (file) |path| try input(ctx, path) else msg.written();
            var text: std.Io.Writer.Allocating = .init(a);
            if (eq(cleanup, "verbatim")) {
                try text.writer.writeAll(raw);
            } else {
                var it = mem.splitScalar(u8, raw, '\n');
                var blank = false;
                while (it.next()) |line| {
                    if (eq(cleanup, "strip") and starts(line, "#")) continue;
                    const trimmed = mem.trimEnd(u8, line, " \r\t");
                    if (trimmed.len == 0) {
                        blank = text.written().len != 0;
                        continue;
                    }
                    if (blank) try text.writer.writeByte('\n');
                    try text.writer.print("{s}\n", .{trimmed});
                    blank = false;
                }
            }
            const who = (try @import("commit_ident.zig").resolve(ctx, &cfg, "COMMITTER", null, null)).ident;
            const data = s.fmt("object {s}\ntype {t}\ntag {s}\ntagger {s} <{s}> {s}\n\n{s}", .{ id.hex(&buf), obj.kind, name, who.name, who.email, who.date, text.written() });
            target = try r.writeObject(.tag, if (no_sign) data else try @import("sign.zig").sign(ctx, &r, &cfg, data, who, key, true));
        }
        var action = s.fmt("tag: tagging {s} ({t})", .{ refs.abbrev(&r, id, 7, &buf), obj.kind });
        if (obj.kind == .commit) {
            const rec = try log.Record.read(&r, id);
            action = s.fmt("tag: tagging {s} ({s}, {s})", .{ refs.abbrev(&r, id, 7, &buf), (try log.Message.parse(a, rec.message)).subject, try @import("log_date.zig").format(ctx, rec.committer.date, .short) });
        }
        try publish(ctx, &s, full, old, target, reflog, action);
        if (old) |prior| if (!prior.eql(target)) try ctx.out.print("Updated tag '{s}' (was {s})\n", .{ name, refs.abbrev(&r, prior, 7, &buf) });
        return;
    }
    if (failed) ctx.exit(1);
}
