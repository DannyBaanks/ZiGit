//! Pair source and destination records before formatting. Exact object IDs
//! are cheap to match. Inexact candidates share a cached span inventory.
const std = @import("std");
const output = @import("diff_output.zig");
const diff = @import("diff.zig");
const Change = output.Change;
const File = output.File;
const Output = output.Output;
const Bytes = []const u8;
const full = 60000;

pub const Options = struct {
    mode: enum { off, rename, copy, harder } = .off,
    threshold: usize = full / 2,
    limit: usize = 1000,
    empty: bool = true,

    pub fn enable(o: *Options, copy: bool, arg: Bytes) !void {
        if (copy) {
            o.mode = if (o.mode == .copy or o.mode == .harder) .harder else .copy;
        } else if (o.mode == .off) o.mode = .rename;
        if (arg.len == 0) return;
        const percent = arg[arg.len - 1] == '%';
        const digits = if (percent) arg[0 .. arg.len - 1] else arg;
        if (digits.len == 0 or digits.len > 9) return error.Usage;
        const n = std.fmt.parseInt(u32, digits, 10) catch return error.Usage;
        const base = if (percent) 100 else std.math.pow(usize, 10, digits.len);
        if (n != 0) o.threshold = @min(full, @as(usize, n) * full / base);
    }
};

const Spans = std.StringHashMapUnmanaged(usize);

fn inventory(o: Output, data: Bytes) !Spans {
    var counts: Spans = .empty;
    const text = !diff.binary(data);
    var start: usize = 0;
    for (data, 0..) |c, i| {
        if (text and c == '\r' and i + 1 < data.len and data[i + 1] == '\n') continue;
        if (c != '\n' and i + 1 - start < 64) continue;
        const part = data[start .. i + 1];
        const key = if (text and std.mem.endsWith(u8, part, "\r\n"))
            try std.mem.concat(o.a, u8, &.{ part[0 .. part.len - 2], "\n" })
        else
            part;
        const item = try counts.getOrPut(o.a, key);
        if (!item.found_existing) item.value_ptr.* = 0;
        item.value_ptr.* += key.len;
        start = i + 1;
    }
    return counts;
}

const Candidate = struct {
    index: usize,
    spans: ?Spans = null,
    assigned: ?usize = null,

    fn similarity(src: *Candidate, dst: *Candidate, o: Output, list: []Change, minimum: usize) !usize {
        const x = &list[src.index].old;
        const y = &list[dst.index].new;
        if (x.mode >> 12 != 8 or y.mode >> 12 != 8) return 0;
        const a = try x.load(o.repo);
        const b = try y.load(o.repo);
        const size = @max(a.len, b.len);
        if (size == 0 or @min(a.len, b.len) * full < size * minimum) return 0;
        if (src.spans == null) src.spans = try inventory(o, a);
        if (dst.spans == null) dst.spans = try inventory(o, b);
        var common: usize = 0;
        var it = src.spans.?.iterator();
        while (it.next()) |item| common += @min(item.value_ptr.*, dst.spans.?.get(item.key_ptr.*) orelse 0);
        return common * full / size;
    }
};

const Pair = struct {
    src: usize,
    dst: usize,
    score: usize,
    basename: bool,
    fn better(_: void, x: Pair, y: Pair) bool {
        if (x.score != y.score) return x.score > y.score;
        if (x.basename != y.basename) return x.basename;
        if (x.dst != y.dst) return x.dst < y.dst;
        return x.src < y.src;
    }
};

fn sameName(x: File, y: File) bool {
    return std.mem.eql(u8, std.fs.path.basename(x.path), std.fs.path.basename(y.path));
}

const Pool = struct {
    list: []Change,
    sources: []Candidate,
    targets: []Candidate,
    opt: Options,
    out: Output,

    fn assign(p: Pool, i: usize, j: usize, score: usize) void {
        const target = &p.targets[j];
        const source = &p.sources[i];
        target.assigned = i;
        source.assigned = j;
        p.list[target.index].score = score / 600;
    }

    fn exact(p: Pool) !void {
        const a = p.out.a;
        var ids: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
        for (p.sources, 0..) |src, i| {
            const item = try ids.getOrPut(a, p.list[src.index].old.oid.bytes());
            if (!item.found_existing) item.value_ptr.* = .empty;
            try item.value_ptr.append(a, i);
        }
        for (p.targets, 0..) |dst, j| {
            const y = p.list[dst.index].new;
            const choices = ids.get(y.oid.bytes()) orelse continue;
            var best: ?usize = null;
            var rank: u8 = 0;
            for (choices.items) |i| {
                const src = p.sources[i];
                const c = p.list[src.index];
                if (c.old.mode >> 12 != y.mode >> 12) continue;
                const unused = src.assigned == null and c.new.mode == 0;
                if (!unused and p.opt.mode == .rename) continue;
                const weight = @as(u8, @intFromBool(unused)) + @as(u8, @intFromBool(sameName(c.old, y)));
                if (best == null or weight > rank) {
                    best = i;
                    rank = weight;
                    if (weight == 2) break;
                }
            }
            if (best) |i| p.assign(i, j, full);
        }
    }

    fn basenames(p: Pool) !void {
        var maps = [2]std.StringHashMapUnmanaged(?usize){ .empty, .empty };
        for ([_][]Candidate{ p.sources, p.targets }, 0..) |set, side| {
            for (set, 0..) |c, i| {
                if (c.assigned != null) continue;
                const f = if (side == 0) p.list[c.index].old else p.list[c.index].new;
                const result = try maps[side].getOrPut(p.out.a, std.fs.path.basename(f.path));
                result.value_ptr.* = if (result.found_existing) null else i;
            }
        }
        const minimum = (full + p.opt.threshold) / 2;
        var iter = maps[0].iterator();
        while (iter.next()) |entry| {
            const i = entry.value_ptr.* orelse continue;
            const j = (maps[1].get(entry.key_ptr.*) orelse continue) orelse continue;
            const score = try p.sources[i].similarity(&p.targets[j], p.out, p.list, minimum);
            if (score >= minimum) p.assign(i, j, score);
        }
    }

    fn remaining(p: Pool, err: *std.Io.Writer) !void {
        var m: usize = 0;
        var n: usize = 0;
        for (p.targets) |d| {
            if (d.assigned == null) n += 1;
        }
        if (n == 0) return;
        for (p.sources) |s| {
            if (s.assigned == null or p.opt.mode != .rename) m += 1;
        }
        if (p.opt.limit != 0 and m * n > p.opt.limit * p.opt.limit) {
            try err.print("warning: exhaustive rename detection was skipped due to too many files.\nwarning: you may want to set your diff.renameLimit variable to at least {d} and retry the command.\n", .{@max(m, n)});
            return;
        }
        var pairs: std.ArrayList(Pair) = .empty;
        for (p.targets, 0..) |*dst, j| {
            if (dst.assigned != null) continue;
            const start = pairs.items.len;
            for (p.sources, 0..) |*src, i| {
                if (src.assigned != null and p.opt.mode == .rename) continue;
                const score = try src.similarity(dst, p.out, p.list, p.opt.threshold);
                if (score == 0 or score < p.opt.threshold) continue;
                const pair = Pair{ .src = i, .dst = j, .score = score, .basename = sameName(p.list[src.index].old, p.list[dst.index].new) };
                try pairs.append(p.out.a, pair);
                std.mem.sort(Pair, pairs.items[start..], {}, Pair.better);
                if (pairs.items.len > start + 4) _ = pairs.pop();
            }
        }
        std.mem.sort(Pair, pairs.items, {}, Pair.better);
        for (0..2) |pass| {
            if (pass == 1 and p.opt.mode == .rename) break;
            for (pairs.items) |pair| {
                if (p.targets[pair.dst].assigned != null) continue;
                const src = p.sources[pair.src];
                if (pass == 0 and (src.assigned != null or p.list[src.index].new.mode != 0)) continue;
                p.assign(pair.src, pair.dst, pair.score);
            }
        }
    }
};

pub fn detect(o: Output, err: *std.Io.Writer, list: []Change, opt: Options) ![]Change {
    var sources: std.ArrayList(Candidate) = .empty;
    var targets: std.ArrayList(Candidate) = .empty;
    const empty = @import("object.zig").hash(o.repo.?.algo, .blob, "");
    for (list, 0..) |c, i| {
        if (c.old.mode == 0o40000 or c.new.mode == 0o40000) continue;
        if (c.old.mode == 0) {
            if (opt.empty or !c.new.oid.eql(empty)) try targets.append(o.a, .{ .index = i });
        } else if (c.new.mode == 0 or opt.mode == .copy or opt.mode == .harder) {
            if (opt.empty or !c.old.oid.eql(empty)) try sources.append(o.a, .{ .index = i });
        }
    }
    if (sources.items.len > 0 and targets.items.len > 0) {
        const pool = Pool{ .sources = sources.items, .targets = targets.items, .opt = opt, .out = o, .list = list };
        try pool.exact();
        if (opt.threshold < full) {
            if (opt.mode == .rename) try pool.basenames();
            try pool.remaining(err);
        }
        // If several targets share a deleted source, only the last one
        // consumes it. Earlier destinations describe copies.
        for (targets.items, 0..) |dst, j| {
            const i = dst.assigned orelse continue;
            sources.items[i].assigned = j;
        }
        for (targets.items, 0..) |dst, j| {
            const src = sources.items[dst.assigned orelse continue];
            const c = &list[dst.index];
            c.old = list[src.index].old;
            c.move = if (src.assigned == j and list[src.index].new.mode == 0) .rename else .copy;
        }
        for (sources.items) |src| {
            const c = &list[src.index];
            if (src.assigned != null and c.new.mode == 0) c.suppressed = true;
        }
    }
    var count: usize = 0;
    for (list) |c| {
        if (c.suppressed or (opt.mode == .harder and c.same())) continue;
        list[count] = c;
        count += 1;
    }
    return list[0..count];
}
