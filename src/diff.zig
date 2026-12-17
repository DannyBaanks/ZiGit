//! Line comparisons. All slices live in the caller's arena. A matching pair
//! is represented by its two original line numbers, even after filtering.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bytes = []const u8;
const Lines = []const Bytes;
const Point = [2]usize;
const Matches = std.ArrayList(Point);

pub const Options = struct {
    context: usize = 3,
    inter: usize = 0,
    indent: bool = true,
    function_context: bool = true,
    space: Space = .exact,
    algorithm: enum { myers, minimal, patience, histogram } = .myers,
};

pub const Edit = struct { start: Point, end: Point };
pub const Script = struct {
    lines: [2]Lines,
    edits: []const Edit,
    added: usize = 0,
    deleted: usize = 0,

    pub fn unified(s: Script, w: *Writer, opt: Options) !void {
        var i: usize = 0;
        var function: Bytes = "";
        var searched: usize = 0;
        while (i < s.edits.len) {
            const first = s.edits[i].start;
            const before = @min(first[0], opt.context);
            const left = first[0] - before;
            var j = i + 1;
            while (j < s.edits.len and s.edits[j].start[0] - s.edits[j - 1].end[0] <= opt.context *| 2 +| opt.inter) j += 1;
            const last = s.edits[j - 1].end;
            const after = @min(s.lines[0].len - last[0], opt.context);
            try w.writeAll("@@ -");
            try range(w, left, last[0] + after - left);
            try w.writeAll(" +");
            try range(w, first[1] - before, last[1] + after - first[1] + before);
            try w.writeAll(" @@");
            var f = left;
            while (f > searched) {
                f -= 1;
                const line = s.lines[0][f];
                if (std.ascii.isAlphabetic(line[0]) or line[0] == '_' or line[0] == '$') {
                    function = std.mem.trimEnd(u8, line[0..@min(line.len, 80)], " \t\n\r\x0b\x0c");
                    break;
                }
            }
            searched = left;
            if (opt.function_context and function.len != 0) try w.print(" {s}", .{function});
            try w.writeByte('\n');
            var pos = first[1] - before;
            for (s.edits[i..j]) |edit| {
                try emit(w, ' ', s.lines[1][pos..edit.start[1]]);
                try emit(w, '-', s.lines[0][edit.start[0]..edit.end[0]]);
                try emit(w, '+', s.lines[1][edit.start[1]..edit.end[1]]);
                pos = edit.end[1];
            }
            try emit(w, ' ', s.lines[1][pos .. pos + after]);
            i = j;
        }
    }

    fn range(w: *Writer, start: usize, count: usize) !void {
        try w.print("{d}", .{start + @as(usize, @intFromBool(count != 0))});
        if (count != 1) try w.print(",{d}", .{count});
    }

    fn emit(w: *Writer, prefix: u8, lines: Lines) !void {
        for (lines) |line| {
            try w.writeByte(prefix);
            try w.writeAll(line);
            if (line[line.len - 1] != '\n') try w.writeAll("\n\\ No newline at end of file\n");
        }
    }
};

pub fn binary(data: Bytes) bool {
    return std.mem.indexOfScalar(u8, data[0..@min(8000, data.len)], 0) != null;
}

pub fn split(a: Allocator, data: Bytes) !Lines {
    var result: std.ArrayList(Bytes) = .empty;
    var rest = data;
    while (rest.len > 0) {
        const end = if (std.mem.indexOfScalar(u8, rest, '\n')) |n| n + 1 else rest.len;
        try result.append(a, rest[0..end]);
        rest = rest[end..];
    }
    return result.items;
}

pub const Space = enum(u8) {
    exact,
    cr,
    eol,
    change,
    all,

    pub fn include(self: *Space, mode: Space) void {
        if (@intFromEnum(mode) > @intFromEnum(self.*)) self.* = mode;
    }

    fn keys(self: Space, a: Allocator, lines: Lines) !Lines {
        if (self == .exact) return lines;
        const result = try a.alloc(Bytes, lines.len);
        for (lines, result) |line, *key| {
            if (self == .cr) {
                const end = line.len - @as(usize, @intFromBool(line[line.len - 1] == '\n'));
                key.* = if (end > 0 and line[end - 1] == '\r' and end != line.len) line[0 .. end - 1] else line[0..end];
                continue;
            }
            const text = std.mem.trimEnd(u8, line, " \t\n\r\x0b\x0c");
            if (self == .eol) {
                key.* = text;
                continue;
            }
            const buf = try a.alloc(u8, text.len);
            var used: usize = 0;
            for (text) |c| {
                if (std.ascii.isWhitespace(c)) {
                    if (self == .all or (used != 0 and buf[used - 1] == ' ')) continue;
                    buf[used] = ' ';
                } else buf[used] = c;
                used += 1;
            }
            key.* = buf[0..used];
        }
        return result;
    }
};

pub fn compare(a: Allocator, old: Bytes, new: Bytes, opt: Options) !Script {
    const lines = [2]Lines{ try split(a, old), try split(a, new) };
    var matches: Matches = .empty;
    try matches.ensureTotalCapacity(a, @min(lines[0].len, lines[1].len) + 1);
    const keys = [2]Lines{ try opt.space.keys(a, lines[0]), try opt.space.keys(a, lines[1]) };
    try alignLines(a, keys, &matches, opt, .{ 0, 0 }, 0);
    matches.appendAssumeCapacity(.{ lines[0].len, lines[1].len });
    for (0..2) |side| compact(matches.items, keys[side], lines[side], side, opt.indent);

    var edits: std.ArrayList(Edit) = .empty;
    var start: Point = .{ 0, 0 };
    var result = Script{ .lines = lines, .edits = &.{} };
    for (matches.items) |end| {
        if (!std.meta.eql(start, end)) {
            try edits.append(a, .{ .start = start, .end = end });
            result.deleted += end[0] - start[0];
            result.added += end[1] - start[1];
        }
        start = .{ end[0] + 1, end[1] + 1 };
    }
    result.edits = edits.items;
    return result;
}

// Recompute uniqueness and frequency inside each gap. Limit nesting on
// adversarial inputs and fall back to a linear-space search.
fn alignLines(a: Allocator, lines: [2]Lines, matches: *Matches, opt: Options, offset: Point, depth: usize) anyerror!void {
    const x = lines[0];
    const y = lines[1];
    if (x.len == 0 or y.len == 0) return;
    const anchors = @import("diff_anchors.zig");
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const runs: []const anchors.Run = if (depth >= 128) &.{} else switch (opt.algorithm) {
        .patience => try anchors.patience(scratch, x, y),
        .histogram => try anchors.histogram(scratch, x, y),
        else => &.{},
    };
    if (runs.len == 0) {
        const first = matches.items.len;
        try myers(a, lines, matches, opt.algorithm == .minimal);
        for (matches.items[first..]) |*m| {
            m[0] += offset[0];
            m[1] += offset[1];
        }
        return;
    }
    var i: usize = 0;
    var j: usize = 0;
    for (0..runs.len + 1) |index| {
        const run = if (index < runs.len) runs[index] else anchors.Run{ .start = .{ x.len, y.len }, .len = 0 };
        var u = run.start[0];
        var v = run.start[1];
        if (opt.algorithm == .patience) {
            if (run.len != 0) {
                while (u > i and v > j and std.mem.eql(u8, x[u - 1], y[v - 1])) {
                    u -= 1;
                    v -= 1;
                }
            }
            while (i < u and j < v and std.mem.eql(u8, x[i], y[j])) {
                matches.appendAssumeCapacity(.{ offset[0] + i, offset[1] + j });
                i += 1;
                j += 1;
            }
        }
        try alignLines(a, .{ x[i..u], y[j..v] }, matches, opt, .{ offset[0] + i, offset[1] + j }, depth + 1);
        i = run.start[0] + run.len;
        j = run.start[1] + run.len;
        for (0..i - u) |k| matches.appendAssumeCapacity(.{ offset[0] + u + k, offset[1] + v + k });
    }
}

const Token = struct { id: usize, line: usize };
const Seq = []const Token;

fn threshold(n: usize) usize {
    var t: usize = 1;
    while (t * t <= n) t *= 2;
    return t;
}

// A very common line in the middle of unrelated text is a poor anchor.
fn isolated(freq: []const usize, i: usize, limit: usize) bool {
    var common: usize = 2;
    var absent: usize = 0;
    for (0..2) |direction| {
        const prior = absent;
        const dist = if (direction == 0) i else freq.len - i - 1;
        for (1..@min(100, dist) + 1) |d| {
            const count = freq[if (direction == 0) i - d else i + d];
            if (count == 0) absent += 1 else if (count >= limit) common += 1 else break;
        }
        if (prior == absent) return false;
    }
    return absent > 3 * common;
}

fn myers(a: Allocator, lines: [2]Lines, matches: *Matches, minimal: bool) !void {
    const x = lines[0];
    const y = lines[1];
    const n = @min(x.len, y.len);
    var lo: usize = 0;
    while (lo < n and std.mem.eql(u8, x[lo], y[lo])) : (lo += 1) matches.appendAssumeCapacity(.{ lo, lo });
    var tail: usize = 0;
    while (lo + tail < n and std.mem.eql(u8, x[x.len - tail - 1], y[y.len - tail - 1])) tail += 1;
    if (lo + tail < n) {
        var ids: std.StringHashMapUnmanaged(usize) = .empty;
        var counts: std.ArrayList(Point) = .empty;
        var seq: [2]Seq = undefined;
        var all: [2][]Token = undefined;
        for (lines, 0..) |file, side| {
            all[side] = try a.alloc(Token, file.len - lo - tail);
            for (file, 0..) |line, i| {
                const item = try ids.getOrPut(a, line);
                if (!item.found_existing) {
                    item.value_ptr.* = counts.items.len;
                    try counts.append(a, .{ 0, 0 });
                }
                const id = item.value_ptr.*;
                counts.items[id][side] += 1;
                if (i >= lo and i < file.len - tail) all[side][i - lo] = .{ .id = id, .line = i };
            }
        }
        for (all, 0..) |tokens, side| {
            const limit = @min(1024, threshold(lines[side].len));
            const freq = try a.alloc(usize, tokens.len);
            for (tokens, freq) |t, *f| f.* = counts.items[t.id][1 - side];
            var kept: usize = 0;
            for (tokens, 0..) |t, i| {
                if (freq[i] == 0 or (freq[i] >= limit and isolated(freq, i, limit))) continue;
                tokens[kept] = t;
                kept += 1;
            }
            seq[side] = tokens[0..kept];
        }
        const size = seq[0].len + seq[1].len + 3;
        const search = Search{ .front = try a.alloc(isize, size), .back = try a.alloc(isize, size), .matches = matches, .limit = @max(256, threshold(size)) };
        search.walk(seq[0], seq[1], minimal);
    }
    while (tail > 0) : (tail -= 1) matches.appendAssumeCapacity(.{ x.len - tail, y.len - tail });
}

fn unsigned(x: isize) usize {
    return @intCast(x);
}
fn signed(x: usize) isize {
    return @intCast(x);
}

// Linear-space Myers. Each frontier stores the x coordinate on diagonal
// x-y. Search both ends, visiting larger diagonals first to resolve ties.
const Search = struct {
    front: []isize,
    back: []isize,
    matches: *Matches,
    limit: usize,

    const Split = struct { p: Point, exact: enum { left, right, both } = .both };

    fn walk(self: Search, x: Seq, y: Seq, minimal: bool) void {
        const n = @min(x.len, y.len);
        var start: usize = 0;
        while (start < n and x[start].id == y[start].id) : (start += 1)
            self.matches.appendAssumeCapacity(.{ x[start].line, y[start].line });
        var suffix: usize = 0;
        while (start + suffix < n and x[x.len - 1 - suffix].id == y[y.len - 1 - suffix].id) suffix += 1;
        if (start + suffix < n) {
            const u = x[start .. x.len - suffix];
            const v = y[start .. y.len - suffix];
            const cut = self.middle(u, v, minimal);
            const p = cut.p;
            self.walk(u[0..p[0]], v[0..p[1]], cut.exact != .right);
            self.walk(u[p[0]..], v[p[1]..], cut.exact != .left);
        }
        while (suffix > 0) : (suffix -= 1)
            self.matches.appendAssumeCapacity(.{ x[x.len - suffix].line, y[y.len - suffix].line });
    }

    // When the search gets expensive, prefer an interior run of at
    // least twenty matches which advances both coordinates substantially.
    // At the cost ceiling, take the most advanced frontier instead.
    fn shortcut(self: Search, a: Seq, b: Seq, low: [2]isize, high: [2]isize, depth: usize, long_run: bool) ?Split {
        const n = signed(a.len);
        const m = signed(b.len);
        var farthest: ?Split = null;
        var distance: isize = 0;
        for ([_][]isize{ self.front, self.back }, 0..) |wave, side| {
            var rank = signed(depth) * 2;
            var candidate: ?Split = null;
            var k = high[side];
            while (k >= low[side]) : (k -= 2) {
                const raw = wave[unsigned(k + m + 1)];
                const x = std.math.clamp(raw, @max(0, k), @min(n, m + k));
                const y = x - k;
                const p = Split{ .p = .{ unsigned(x), unsigned(y) }, .exact = if (side == 0) .left else .right };
                const dx = if (side == 0) x else n - x;
                const dy = if (side == 0) y else m - y;
                // Keep the first equal-distance diagonal in each wave.
                // Between waves a tie favors the backward search.
                const d = dx + dy;
                if (d > 0 and d < n + m and (d > distance or (d == distance and side == 1 and farthest.?.exact == .left))) {
                    distance = d;
                    farthest = p;
                }
                if (!long_run or depth <= 256 or @min(dx, dy) <= rank or dx >= n or dy >= m) continue;
                const i = unsigned(if (side == 0) x - 20 else x);
                const j = unsigned(if (side == 0) y - 20 else y);
                for (0..20) |r| {
                    if (a[i + r].id != b[j + r].id) break;
                } else {
                    candidate = p;
                    rank = @min(dx, dy);
                }
            }
            if (candidate != null) return candidate;
        }
        return if (depth >= self.limit) farthest else null;
    }

    fn middle(self: Search, a: Seq, b: Seq, minimal: bool) Split {
        const n = signed(a.len);
        const m = signed(b.len);
        const offset = m + 1;
        const odd = @mod(n + m, 2) != 0;
        var low = [2]isize{ 0, n - m };
        var high = low;
        self.front[unsigned(offset)] = 0;
        self.back[unsigned(n + 1)] = n;
        var depth: usize = 1;
        while (true) : (depth += 1) {
            var long_run = false;
            for ([_][]isize{ self.front, self.back }, 0..) |wave, side| {
                const forward = side == 0;
                const other = if (forward) self.back else self.front;
                const invalid: isize = if (forward) -1 else n + m + 1;
                low[side] += if (low[side] == -m) @as(isize, 1) else -1;
                high[side] += if (high[side] == n) @as(isize, -1) else 1;
                wave[unsigned(offset + low[side] - 1)] = invalid;
                wave[unsigned(offset + high[side] + 1)] = invalid;
                var k = high[side];
                while (k >= low[side]) : (k -= 2) {
                    const j = unsigned(k + offset);
                    var i = if (forward) @max(wave[j - 1] + 1, wave[j + 1]) else @min(wave[j - 1], wave[j + 1] - 1);
                    const start = i;
                    if (forward) {
                        while (i < n and i - k < m and a[unsigned(i)].id == b[unsigned(i - k)].id) i += 1;
                    } else {
                        while (i > 0 and i - k > 0 and a[unsigned(i - 1)].id == b[unsigned(i - k - 1)].id) i -= 1;
                    }
                    if (@abs(i - start) > 20) long_run = true;
                    wave[j] = i;
                    if (odd == forward and k >= low[1 - side] and k <= high[1 - side] and
                        (if (forward) i >= other[j] else i <= other[j])) return .{ .p = .{ unsigned(i), unsigned(i - k) } };
                }
            }
            if (!minimal and (depth >= self.limit or (depth > 256 and long_run))) {
                if (self.shortcut(a, b, low, high, depth, long_run)) |p| return p;
            }
        }
    }
};

fn gapStart(p: []const Point, i: usize, side: usize) usize {
    return if (i == 0) 0 else p[i - 1][side] + 1;
}

// The gap before a match can move by replacing that match with another
// occurrence. Moving it across a nonempty gap joins the two edits.
fn compact(p: []Point, keys: Lines, lines: Lines, side: usize, indent: bool) void {
    var i: usize = 0;
    while (i < p.len) : (i += 1) {
        if (gapStart(p, i, side) == p[i][side]) continue;
        var first: usize = undefined;
        var aligned: ?usize = null;
        while (true) {
            const size = p[i][side] - gapStart(p, i, side);
            while (i > 0 and std.mem.eql(u8, keys[p[i - 1][side]], keys[p[i][side] - 1])) {
                p[i - 1][side] = p[i][side] - 1;
                i -= 1;
            }
            first = i;
            aligned = null;
            while (true) {
                if (gapStart(p, i, 1 - side) != p[i][1 - side]) aligned = i;
                const start = gapStart(p, i, side);
                if (i + 1 == p.len or !std.mem.eql(u8, keys[start], keys[p[i][side]])) break;
                p[i][side] = start;
                i += 1;
            }
            if (p[i][side] - gapStart(p, i, side) == size) break;
        }
        var target = aligned orelse i;
        if (indent and first < i and aligned == null) {
            const end = p[i][side];
            const start = gapStart(p, i, side);
            const span = @min(i - first, 100, end - start + 1);
            var best: ?Score = null;
            for (i - span..i + 1) |j| {
                const score = Score.at(lines, start - (i - j)).plus(Score.at(lines, end - (i - j)));
                if (best == null or score.prefer(best.?)) {
                    best = score;
                    target = j;
                }
            }
        }
        while (i > target) : (i -= 1) p[i - 1][side] = p[i][side] - 1;
    }
}

fn indentation(line: Bytes) i32 {
    var width: i32 = 0;
    for (line) |c| {
        if (!std.ascii.isWhitespace(c)) return width;
        width = if (c == '\t') (width + 8) & ~@as(i32, 7) else width + 1;
        if (width >= 200) return 200;
    }
    return -1;
}

const Score = struct {
    depth: i32,
    cost: i32,

    fn plus(a: Score, b: Score) Score {
        return .{ .depth = a.depth + b.depth, .cost = a.cost + b.cost };
    }
    fn prefer(a: Score, b: Score) bool {
        return a.cost - b.cost + 60 * @as(i32, std.math.sign(a.depth - b.depth)) <= 0;
    }

    // Git's indent heuristic weighs indentation changes and blank lines at
    // both boundaries. In a tie the later placement wins.
    fn at(lines: Lines, pos: usize) Score {
        var blanks = [2]i32{ 0, 0 };
        var neighbor = [2]i32{ -1, -1 };
        for (0..2) |s| {
            const available = if (s == 0) pos else lines.len -| (pos + 1);
            for (1..@min(20, available) + 1) |d| {
                neighbor[s] = indentation(lines[if (s == 0) pos - d else pos + d]);
                if (neighbor[s] >= 0) break;
                blanks[s] += 1;
                if (blanks[s] == 20) neighbor[s] = 0;
            }
        }
        const here = if (pos == lines.len) -1 else indentation(lines[pos]);
        const post = if (here < 0) 1 + blanks[1] else 0;
        const total = blanks[0] + post;
        const curr = if (here < 0) neighbor[1] else here;
        const prev = neighbor[0];
        var cost = 6 * post - 30 * total;
        if (pos == 0) cost += 1;
        if (pos == lines.len) cost += 21;
        if (curr >= 0 and prev >= 0) {
            if (curr > prev) cost += if (total > 0) @as(i32, 10) else -4;
            if (curr < prev) cost += if (total > 0) @as(i32, 17) else if (neighbor[1] > curr) @as(i32, 24) else 23;
        }
        return .{ .depth = curr, .cost = cost };
    }
};

test "slides insertion to blank boundary and preserves missing newline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Writer.Allocating = .init(a);
    const script = try compare(a, "f\n\nold", "f\n\nnew\n\nold", .{});
    try script.unified(&out.writer, .{});
    try std.testing.expectEqualStrings("@@ -1,3 +1,5 @@\n f\n \n+new\n+\n old\n\\ No newline at end of file\n", out.written());
}
