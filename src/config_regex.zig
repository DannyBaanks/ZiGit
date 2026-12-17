//! Byte-oriented extended regular expressions for config filters.
//! Thompson NFA: at most one visit per instruction per input position.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Class = enum { alpha, alnum, digit, space, lower, upper, blank, xdigit, cntrl, graph, print, punct };
const Set = std.StaticBitSet(256);
const Error = error{InvalidPattern} || Allocator.Error;
const Op = struct {
    kind: enum { accept, jump, split, bol, eol, byte },
    next: usize = 0,
    alt: usize = 0,
    bytes: Set = Set.initEmpty(),
};

pub const Regex = struct {
    code: []const Op,
    seen: []bool,
    current: []usize,
    next: []usize,

    pub fn compile(a: Allocator, pattern: Str) Error!Regex {
        var b: Builder = .{ .a = a, .s = pattern };
        _ = try b.emit(.{ .kind = .jump });
        try b.expression(0, 0);
        if (b.i != pattern.len) return error.InvalidPattern;
        _ = try b.emit(.{ .kind = .accept });
        const n = b.code.items.len;
        return .{ .code = b.code.items, .seen = try a.alloc(bool, n), .current = try a.alloc(usize, n), .next = try a.alloc(usize, n) };
    }

    fn push(r: Regex, pc: usize, count: *usize) void {
        if (r.seen[pc]) return;
        r.seen[pc] = true;
        r.current[count.*] = pc;
        count.* += 1;
    }

    pub fn matches(r: Regex, s: Str) bool {
        var work = r;
        var n: usize = 0;
        @memset(work.seen, false);
        for (0..s.len + 1) |pos| {
            work.push(0, &n);
            var next_n: usize = 0;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const op = work.code[work.current[i]];
                switch (op.kind) {
                    .accept => return true,
                    .jump => work.push(op.next, &n),
                    .split => {
                        work.push(op.next, &n);
                        work.push(op.alt, &n);
                    },
                    .bol => if (pos == 0) work.push(op.next, &n),
                    .eol => if (pos == s.len) work.push(op.next, &n),
                    .byte => if (pos < s.len and op.bytes.isSet(s[pos])) {
                        work.next[next_n] = op.next;
                        next_n += 1;
                    },
                }
            }
            for (work.current[0..n]) |pc| work.seen[pc] = false;
            n = 0;
            for (work.next[0..next_n]) |pc| work.push(pc, &n);
        }
        return false;
    }
};

const Builder = struct {
    a: Allocator,
    code: std.ArrayList(Op) = .empty,
    s: Str,
    i: usize = 0,

    fn emit(b: *Builder, op: Op) Error!usize {
        const pc = b.code.items.len;
        try b.code.append(b.a, op);
        return pc;
    }
    fn eat(b: *Builder, c: u8) bool {
        if (b.i == b.s.len or b.s[b.i] != c) return false;
        b.i += 1;
        return true;
    }
    fn expression(b: *Builder, start: usize, depth: usize) Error!void {
        if (depth > 128) return error.InvalidPattern;
        const exit = try b.emit(.{ .kind = .jump });
        var branch = start;
        while (true) {
            b.code.items[branch].next = b.code.items.len;
            while (b.i < b.s.len and b.s[b.i] != ')' and b.s[b.i] != '|') {
                const before = try b.emit(.{ .kind = .jump, .next = b.code.items.len + 1 });
                if (b.eat('(')) {
                    const inner = try b.emit(.{ .kind = .jump });
                    try b.expression(inner, depth + 1);
                    if (!b.eat(')')) return error.InvalidPattern;
                } else {
                    var op: Op = .{ .kind = .byte, .next = b.code.items.len + 1 };
                    if (b.eat('^')) op.kind = .bol else if (b.eat('$')) op.kind = .eol else if (b.eat('.')) op.bytes = Set.initFull() else if (b.eat('[')) op.bytes = try b.bracket() else {
                        if (b.eat('\\')) {
                            if (b.i == b.s.len or std.ascii.isDigit(b.s[b.i])) return error.InvalidPattern;
                        } else if (std.mem.indexOfScalar(u8, "*+?", b.s[b.i]) != null) return error.InvalidPattern;
                        op.bytes.set(b.s[b.i]);
                        b.i += 1;
                    }
                    _ = try b.emit(op);
                }
                if (b.eat('*') or b.eat('+') or b.eat('?')) {
                    const kind = b.s[b.i - 1];
                    if (kind != '?') _ = try b.emit(.{ .kind = .split, .next = before + 1, .alt = b.code.items.len + 1 });
                    if (kind != '+') {
                        b.code.items[before].kind = .split;
                        b.code.items[before].alt = b.code.items.len;
                    }
                } else if (b.eat('{')) try b.interval(before);
            }
            _ = try b.emit(.{ .kind = .jump, .next = exit });
            if (!b.eat('|')) break;
            const alt = try b.emit(.{ .kind = .jump });
            b.code.items[branch].kind = .split;
            b.code.items[branch].alt = alt;
            branch = alt;
        }
        b.code.items[exit].next = b.code.items.len;
    }
    fn number(b: *Builder) Error!usize {
        const start = b.i;
        while (b.i < b.s.len and std.ascii.isDigit(b.s[b.i])) b.i += 1;
        if (start == b.i) return error.InvalidPattern;
        return std.fmt.parseInt(u15, b.s[start..b.i], 10) catch error.InvalidPattern;
    }

    // Each atom starts with a jump. For an optional copy, change it to
    // a split whose second arm skips the copy. Bound nested expansions.
    fn interval(b: *Builder, start: usize) Error!void {
        const min = try b.number();
        const max: ?usize = if (b.eat(',')) (if (b.i < b.s.len and b.s[b.i] == '}') null else try b.number()) else min;
        if (!b.eat('}') or (max != null and max.? < min)) return error.InvalidPattern;
        const copies = max orelse @max(min, 1);
        const width = b.code.items.len - start;
        if (copies * width > 262144) return error.InvalidPattern;
        if (copies == 0) {
            b.code.shrinkRetainingCapacity(start);
            return;
        }
        for (1..copies) |n| {
            for (start..start + width) |pc| {
                var op = b.code.items[pc];
                op.next += n * width;
                if (op.kind == .split) op.alt += n * width;
                _ = try b.emit(op);
            }
        }
        if (max == null) _ = try b.emit(.{ .kind = .split, .next = start + (copies - 1) * width + 1, .alt = b.code.items.len + 1 });
        for (min..copies) |n| {
            const pc = start + n * width;
            b.code.items[pc].kind = .split;
            b.code.items[pc].alt = if (max == null) b.code.items.len else pc + width;
        }
    }

    fn bracket(b: *Builder) Error!Set {
        const invert = b.eat('^');
        var bytes = Set.initEmpty();
        var first = true;
        while (b.i < b.s.len) : (first = false) {
            if (!first and b.eat(']')) {
                if (invert) bytes.toggleAll();
                return bytes;
            }
            const c = b.s[b.i];
            b.i += 1;
            if (c == '[' and b.eat(':')) {
                const end = std.mem.indexOfPos(u8, b.s, b.i, ":]") orelse return error.InvalidPattern;
                const class = b.s[b.i..end];
                for (0..128) |j| {
                    const x: u8 = @intCast(j);
                    const ok = switch (std.meta.stringToEnum(Class, class) orelse return error.InvalidPattern) {
                        .alpha => std.ascii.isAlphabetic(x),
                        .alnum => std.ascii.isAlphanumeric(x),
                        .digit => std.ascii.isDigit(x),
                        .space => std.ascii.isWhitespace(x),
                        .lower => std.ascii.isLower(x),
                        .upper => std.ascii.isUpper(x),
                        .blank => x == ' ' or x == '\t',
                        .xdigit => std.ascii.isHex(x),
                        .cntrl => x < 32 or x == 127,
                        .graph => x > 32 and x < 127,
                        .print => x >= 32 and x < 127,
                        .punct => x > 32 and x < 127 and !std.ascii.isAlphanumeric(x),
                    };
                    if (ok) bytes.set(j);
                }
                b.i = end + 2;
            } else if (b.i + 1 < b.s.len and b.s[b.i] == '-' and b.s[b.i + 1] != ']') {
                const last = b.s[b.i + 1];
                if (c > last) return error.InvalidPattern;
                for (c..@as(usize, last) + 1) |j| bytes.set(j);
                b.i += 2;
            } else bytes.set(c);
        }
        return error.InvalidPattern;
    }
};

test "anchors, repeats, alternation, classes and empty cycles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const re = try Regex.compile(arena.allocator(), "^(a*|b+)*\\.[[:digit:]X-Z]?$");
    try std.testing.expect(re.matches("aabba.Z"));
    try std.testing.expect(re.matches("."));
    try std.testing.expect(!re.matches("a.99"));
    try std.testing.expectError(error.InvalidPattern, Regex.compile(arena.allocator(), "["));
}
