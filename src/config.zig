//! Git config syntax. Keep physical spans alongside decoded entries so edits
//! can copy every untouched byte, including comments and line endings.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Arena = std.heap.ArenaAllocator;
const Syntax = error{BadConfig} || Allocator.Error;

pub const Entry = struct {
    section: Str,
    key: Str,
    name: Str,
    value: Str,
    implicit: bool,
    start: usize,
    end: usize,
    line: usize,

    pub fn raw(e: Entry) Str {
        return if (e.implicit) "" else e.value;
    }
};

pub const Section = struct {
    name: Str,
    spelling: Str,
    start: usize,
    close: usize,
    insert: usize,
    first: usize,
    last: usize,
    commented: bool = false,
    preceded_by_comment: bool = false,
};

pub const Config = struct {
    storage: Arena.State = .{},
    entries: std.ArrayList(Entry) = .empty,
    sections: std.ArrayList(Section) = .empty,
    bad_line: ?usize = null,

    pub fn deinit(cfg: *Config, gpa: Allocator) void {
        cfg.storage.promote(gpa).deinit();
    }

    pub fn get(cfg: *const Config, section: Str, key: Str) ?Str {
        var i = cfg.entries.items.len;
        while (i > 0) {
            i -= 1;
            const e = cfg.entries.items[i];
            if (sameSection(e.section, section) and std.ascii.eqlIgnoreCase(e.key, key)) return e.value;
        }
        return null;
    }
};

pub fn sameSection(a: Str, b: Str) bool {
    const n = std.mem.indexOfScalar(u8, a, '.') orelse a.len;
    return a.len == b.len and std.ascii.eqlIgnoreCase(a[0..n], b[0..n]) and std.mem.eql(u8, a[n..], b[n..]);
}

pub fn nameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-';
}

pub fn parse(gpa: Allocator, text: Str) Syntax!Config {
    var cfg = try parsePrefix(gpa, text);
    if (cfg.bad_line != null) {
        cfg.deinit(gpa);
        return error.BadConfig;
    }
    return cfg;
}

/// --list can print the valid prefix before reporting a syntax error.
pub fn parsePrefix(gpa: Allocator, text: Str) Allocator.Error!Config {
    var arena = Arena.init(gpa);
    errdefer arena.deinit();
    var p: Parser = .{ .a = arena.allocator(), .text = text };
    if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) p.i = 3;
    p.run() catch |err| switch (err) {
        error.BadConfig => p.cfg.bad_line = p.line,
        else => |e| return e,
    };
    p.cfg.storage = arena.state;
    return p.cfg;
}

const Parser = struct {
    a: Allocator,
    text: Str,
    cfg: Config = .{},
    i: usize = 0,
    line: usize = 1,
    after_comment: bool = false,

    fn peek(p: *Parser) u8 {
        return if (p.i < p.text.len) p.text[p.i] else '\n';
    }

    fn space(p: *Parser) void {
        while (p.peek() != '\n' and std.ascii.isWhitespace(p.peek())) p.i += 1;
    }

    fn newline(p: *Parser) void {
        if (p.i < p.text.len) {
            p.i += 1;
            p.line += 1;
        }
    }

    fn comment(p: *Parser) void {
        while (p.peek() != '\n') p.i += 1;
    }

    fn run(p: *Parser) Syntax!void {
        while (p.i < p.text.len) {
            const start = p.i;
            p.space();
            switch (p.peek()) {
                '\n' => p.newline(),
                '#', ';' => {
                    p.after_comment = true;
                    if (p.cfg.sections.getLastOrNull() != null) p.cfg.sections.items[p.cfg.sections.items.len - 1].commented = true;
                    p.comment();
                    p.newline();
                },
                '[' => try p.header(start),
                else => try p.entry(start),
            }
        }
    }

    fn header(p: *Parser, start: usize) Syntax!void {
        p.i += 1;
        const base = p.i;
        while (nameChar(p.peek()) or p.peek() == '.') p.i += 1;
        if (p.i == base) return error.BadConfig;
        const original = p.text[base..p.i];
        var spelling = original;
        var name: Str = try std.ascii.allocLowerString(p.a, original);
        if (p.peek() != ']') {
            p.space();
            if (p.peek() != '"' or p.i == base + original.len) return error.BadConfig;
            p.i += 1;
            var sub: std.ArrayList(u8) = .empty;
            while (p.peek() != '"') {
                if (p.peek() == '\\') p.i += 1;
                if (p.peek() == '\n' or p.peek() == 0) return error.BadConfig;
                try sub.append(p.a, p.peek());
                p.i += 1;
            }
            p.i += 1;
            if (p.peek() != ']') return error.BadConfig;
            spelling = try std.fmt.allocPrint(p.a, "{s}.{s}", .{ original, sub.items });
            name = try std.fmt.allocPrint(p.a, "{s}.{s}", .{ name, sub.items });
        }
        p.i += 1;
        const close = p.i;
        p.space();
        const commented = p.peek() == '#' or p.peek() == ';';
        if (commented) p.comment();
        if (p.peek() == '\n') p.newline();
        const n = p.cfg.entries.items.len;
        try p.cfg.sections.append(p.a, .{ .name = name, .spelling = spelling, .start = start, .close = close, .insert = if (close < p.text.len and (p.text[close] == '\n' or p.text[close] == '\r')) p.i else close, .first = n, .last = n, .commented = commented, .preceded_by_comment = p.after_comment });
        p.after_comment = false;
    }

    fn entry(p: *Parser, start: usize) Syntax!void {
        const key_start = p.i;
        if (!std.ascii.isAlphabetic(p.peek())) return error.BadConfig;
        while (nameChar(p.peek())) p.i += 1;
        const key = try std.ascii.allocLowerString(p.a, p.text[key_start..p.i]);
        p.space();
        const implicit = p.peek() != '=';
        if (implicit and p.peek() != '\n') return error.BadConfig;
        const v = if (implicit) "true" else try p.value();
        const line = p.line;
        p.newline();
        var section: Str = "";
        if (p.cfg.sections.items.len != 0) {
            const s = &p.cfg.sections.items[p.cfg.sections.items.len - 1];
            s.last += 1;
            s.insert = p.i;
            section = s.name;
        }
        const name = if (section.len == 0) key else try std.fmt.allocPrint(p.a, "{s}.{s}", .{ section, key });
        try p.cfg.entries.append(p.a, .{ .section = section, .key = key, .name = name, .value = v, .implicit = implicit, .start = start, .end = p.i, .line = line });
        p.after_comment = false;
    }

    fn value(p: *Parser) Syntax!Str {
        p.i += 1;
        var out: std.ArrayList(u8) = .empty;
        var quoted = false;
        var spaces: usize = 0;
        while (p.peek() != '\n') {
            const c = p.peek();
            p.i += 1;
            if (c == '\r' and p.peek() == '\n') continue;
            if (!quoted) {
                if (c == '#' or c == ';') {
                    p.comment();
                    break;
                }
                if (std.ascii.isWhitespace(c)) {
                    if (out.items.len != 0) spaces += 1;
                    continue;
                }
            }
            try out.appendNTimes(p.a, ' ', spaces);
            spaces = 0;
            switch (c) {
                '"' => quoted = !quoted,
                '\\' => {
                    if (p.peek() == '\r' and p.i + 1 < p.text.len and p.text[p.i + 1] == '\n') p.i += 1;
                    const esc = p.peek();
                    if (esc == '\n') {
                        p.newline();
                        continue;
                    }
                    p.i += 1;
                    try out.append(p.a, switch (esc) {
                        'n' => '\n',
                        'b' => 8,
                        't' => '\t',
                        '"', '\\' => esc,
                        else => return error.BadConfig,
                    });
                },
                else => try out.append(p.a, c),
            }
        }
        if (quoted) return error.BadConfig;
        return std.mem.sliceTo(out.items, 0);
    }
};

pub fn boolWord(value: Str) ?bool {
    if (value.len == 0) return false;
    for ([_]Str{ "true", "yes", "on" }) |word| if (std.ascii.eqlIgnoreCase(word, value)) return true;
    for ([_]Str{ "false", "no", "off" }) |word| if (std.ascii.eqlIgnoreCase(word, value)) return false;
    return null;
}

pub fn integer(comptime T: type, value: Str) error{ InvalidCharacter, Overflow }!T {
    var s = std.mem.trimStart(u8, value, " \n\r\t\x0b\x0c");
    const negative = s.len != 0 and s[0] == '-';
    if (negative or (s.len != 0 and s[0] == '+')) s = s[1..];
    if (s.len == 0) return error.InvalidCharacter;
    const scale: T = switch (std.ascii.toLower(s[s.len - 1])) {
        'k' => 1 << 10,
        'm' => 1 << 20,
        'g' => 1 << 30,
        else => 1,
    };
    if (scale != 1) s = s[0 .. s.len - 1];
    const hex = s.len >= 2 and s[0] == '0' and std.ascii.toLower(s[1]) == 'x';
    const binary = s.len >= 2 and s[0] == '0' and std.ascii.toLower(s[1]) == 'b';
    const base: u8 = if (hex) 16 else if (binary) 2 else if (s.len > 1 and s[0] == '0') 8 else 10;
    if (hex or binary) s = s[2..];
    if (s.len == 0) return error.InvalidCharacter;
    var n: T = 0;
    for (s) |c| {
        const d = std.fmt.charToDigit(c, base) catch return error.InvalidCharacter;
        n = try std.math.add(T, try std.math.mul(T, n, base), d);
    }
    n = try std.math.mul(T, n, scale);
    return if (negative) -n else n;
}

test "decoded spans and last value" {
    const a = std.testing.allocator;
    var cfg = try parse(a, "\xef\xbb\xbf[Foo.Bar]\r\n Key=old\n[Foo \"bar\"] kEY = \" a#\"\\\n b\\t; ignored\nbare\nempty=\n");
    defer cfg.deinit(a);
    try std.testing.expectEqualStrings(" a# b\t", cfg.get("FOO.bar", "key").?);
    try std.testing.expect(cfg.get("foo.Bar", "key") == null);
    try std.testing.expectEqualStrings("true", cfg.get("foo.bar", "bare").?);
    try std.testing.expectEqualStrings("", cfg.get("foo.bar", "empty").?);
    try std.testing.expectError(error.BadConfig, parse(a, "[x]\ny=bad\\q"));
}

test "integer range after scaling" {
    try std.testing.expectEqual(@as(i64, -2048), try integer(i64, "-2K"));
    try std.testing.expectError(error.Overflow, integer(i32, "2g"));
    try std.testing.expectError(error.InvalidCharacter, integer(i64, "1_2"));
}
