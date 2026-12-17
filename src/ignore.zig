//! Per-directory exclude rules. Cache each source once per command. An
//! excluded ancestor wins before any descendant's rules are consulted.
const std = @import("std");
const mem = std.mem;
const ci = @import("cmd_index.zig");
const State = ci.State;
const Str = []const u8;
const Dir = std.Io.Dir;

pub const Rule = struct {
    source: Str,
    number: usize,
    raw: Str,
    pattern: Str,
    negative: bool,
    directory: bool,
    anchored: bool,
};

fn endOfLine(line: Str) usize {
    var end: usize = 0;
    var escape = false;
    for (line, 0..) |c, i| {
        if (escape or c != ' ') end = i + 1;
        escape = !escape and c == '\\';
    }
    return end;
}

pub const Matcher = struct {
    s: *State,
    common: []const Rule,
    files: std.StringHashMapUnmanaged([]const Rule) = .empty,
    scratch: []bool = &.{},
    fold: bool,

    pub fn init(s: *State) !Matcher {
        const a = s.ctx.gpa;
        const env = s.ctx.env;
        const home = env.get("HOME");
        var m: Matcher = .{ .s = s, .common = &.{}, .fold = ci.enabled(s.cfg.get("core", "ignorecase"), false) };
        var rules: std.ArrayList(Rule) = .empty;
        const xdg = env.get("XDG_CONFIG_HOME") orelse "";
        var global = s.cfg.get("core", "excludesfile") orelse
            if (xdg.len != 0) try std.fs.path.join(a, &.{ xdg, "git/ignore" }) else if (home) |h| try std.fs.path.join(a, &.{ h, ".config/git/ignore" }) else "";
        if (mem.startsWith(u8, global, "~/") and home != null) global = try std.fs.path.join(a, &.{ home.?, global[2..] });
        if (global.len != 0) try m.load(&rules, global, try std.fs.path.resolve(a, &.{ s.root, global }), false);
        try m.load(&rules, ".git/info/exclude", try std.fs.path.join(a, &.{ @import("attr.zig").commonPath(s.repo), "info/exclude" }), false);
        m.common = rules.items;
        return m;
    }

    fn load(m: *Matcher, list: *std.ArrayList(Rule), name: Str, file: Str, local: bool) !void {
        const ctx = m.s.ctx;
        var data: Str = if (Dir.cwd().statFile(ctx.io, file, .{ .follow_symlinks = !local })) |st| blk: {
            if (st.kind == .sym_link) {
                try ctx.err.print("warning: unable to access '{s}': Too many levels of symbolic links\n", .{name});
                return;
            }
            if (st.kind != .file) return;
            break :blk Dir.cwd().readFileAlloc(ctx.io, file, ctx.gpa, .unlimited) catch return;
        } else |err| blk: {
            if (!local or err != error.FileNotFound) return;
            const entry = m.s.idx.find(name) orelse return;
            if (entry.flags & @import("index.zig").skip == 0) return;
            break :blk (try m.s.repo.readObject(&entry.oid)).data;
        };
        if (mem.startsWith(u8, data, "\xef\xbb\xbf")) data = data[3..];
        var lines = mem.splitScalar(u8, data, '\n');
        var number: usize = 0;
        while (lines.next()) |line| {
            number += 1;
            const raw = line[0..endOfLine(mem.trimEnd(u8, line, "\r"))];
            if (raw.len == 0 or raw[0] == '#') continue;
            const neg = raw[0] == '!';
            const dir = raw[raw.len - 1] == '/';
            var pattern = raw[@intFromBool(neg) .. raw.len - @as(usize, @intFromBool(dir))];
            const anchored = mem.indexOfScalar(u8, pattern, '/') != null;
            if (mem.startsWith(u8, pattern, "/")) pattern = pattern[1..];
            if (pattern.len == 0) continue;
            try list.append(ctx.gpa, .{ .source = name, .number = number, .raw = raw, .pattern = pattern, .negative = neg, .directory = dir, .anchored = anchored });
        }
    }

    fn localRules(m: *Matcher, prefix: Str) ![]const Rule {
        const a = m.s.ctx.gpa;
        const slot = try m.files.getOrPut(a, prefix);
        if (!slot.found_existing) {
            const name = try mem.concat(a, u8, &.{ prefix, ".gitignore" });
            var rules: std.ArrayList(Rule) = .empty;
            try m.load(&rules, name, try m.s.workPath(name), true);
            slot.value_ptr.* = rules.items;
        }
        return slot.value_ptr.*;
    }

    pub fn match(m: *Matcher, path: Str, directory: bool) !?Rule {
        for (path, 0..) |c, i| {
            if (c == '/') {
                if (try m.one(path[0..i], true)) |r| if (!r.negative) return r;
            }
        }
        return m.one(path, directory);
    }

    /// For a walker which already pruned excluded ancestors.
    pub fn one(m: *Matcher, path: Str, directory: bool) !?Rule {
        const base = std.fs.path.basename(path);
        var prefix = path[0 .. path.len - base.len];
        while (true) {
            if (try m.lookup(try m.localRules(prefix), path[prefix.len..], base, directory)) |r| return r;
            if (prefix.len == 0) break;
            const parent = prefix[0 .. prefix.len - 1];
            prefix = parent[0 .. parent.len - std.fs.path.basename(parent).len];
        }
        return m.lookup(m.common, path, base, directory);
    }

    fn lookup(m: *Matcher, rules: []const Rule, rel: Str, base: Str, directory: bool) !?Rule {
        var i = rules.len;
        while (i > 0) {
            i -= 1;
            const r = rules[i];
            if (r.directory and !directory) continue;
            if (try m.glob(r.pattern, if (r.anchored) rel else base)) return r;
        }
        return null;
    }

    pub fn glob(m: *Matcher, pat: Str, text: Str) !bool {
        var g: Glob = .{ .allocator = m.s.ctx.gpa, .fold = m.fold, .scratch = m.scratch };
        defer m.scratch = g.scratch;
        return g.glob(pat, text);
    }
};

pub const Glob = struct {
    allocator: mem.Allocator,
    fold: bool = false,
    scratch: []bool = &.{},
    fn lower(m: *Glob, c: u8) u8 {
        return if (m.fold) std.ascii.toLower(c) else c;
    }

    fn characterClass(m: *Glob, name: Str, c: u8) bool {
        const ascii = std.ascii;
        if (mem.eql(u8, name, "digit")) return ascii.isDigit(c);
        if (mem.eql(u8, name, "xdigit")) return ascii.isHex(c);
        if (mem.eql(u8, name, "alpha")) return ascii.isAlphabetic(c);
        if (mem.eql(u8, name, "alnum")) return ascii.isAlphanumeric(c);
        if (mem.eql(u8, name, "lower")) return ascii.isLower(m.lower(c));
        if (mem.eql(u8, name, "upper")) return if (m.fold) ascii.isAlphabetic(c) else ascii.isUpper(c);
        if (mem.eql(u8, name, "blank")) return c == ' ' or c == '\t';
        if (mem.eql(u8, name, "space")) return ascii.isWhitespace(c);
        if (mem.eql(u8, name, "cntrl")) return ascii.isControl(c);
        if (mem.eql(u8, name, "graph")) return ascii.isGraphical(c);
        if (mem.eql(u8, name, "print")) return ascii.isPrint(c);
        if (mem.eql(u8, name, "punct")) return ascii.isPunctuation(c);
        return false;
    }

    fn classEnd(pattern: Str, start: usize) ?usize {
        if (!mem.startsWith(u8, pattern[start..], "[:")) return null;
        const colon = mem.indexOfPos(u8, pattern, start + 2, ":]") orelse return null;
        return colon + 1;
    }

    fn bracket(m: *Glob, pat: Str, c: u8) bool {
        const invert = pat[0] == '!' or pat[0] == '^';
        var i: usize = @intFromBool(invert);
        while (i < pat.len) : (i += 1) {
            if (classEnd(pat, i)) |end| {
                if (m.characterClass(pat[i + 2 .. end - 1], c)) return !invert;
                i = end;
                continue;
            }
            if (pat[i] == '\\' and i + 1 < pat.len) i += 1;
            const lo = m.lower(pat[i]);
            if (i + 2 < pat.len and pat[i + 1] == '-') {
                i += 2;
                if (pat[i] == '\\' and i + 1 < pat.len) i += 1;
                if (lo <= m.lower(c) and m.lower(c) <= m.lower(pat[i])) return !invert;
            } else if (lo == m.lower(c)) return !invert;
        }
        return invert;
    }

    // reachable[j] means that the pattern so far consumed j bytes. Stars
    // propagate forward, single-byte tokens backward, without backtracking.
    pub fn glob(m: *Glob, pat: Str, text: Str) !bool {
        if (mem.indexOfAny(u8, pat, "*?[\\") == null)
            return if (m.fold) std.ascii.eqlIgnoreCase(pat, text) else mem.eql(u8, pat, text);
        if (m.scratch.len <= text.len) m.scratch = try m.allocator.alloc(bool, 2 * (text.len + 1));
        const reachable = m.scratch[0 .. text.len + 1];
        @memset(reachable, false);
        reachable[0] = true;
        var i: usize = 0;
        while (i < pat.len) : (i += 1) {
            const token = pat[i];
            if (token == '*') {
                const begin = i;
                while (i + 1 < pat.len and pat[i + 1] == '*') i += 1;
                const recursive = i > begin and (begin == 0 or pat[begin - 1] == '/') and (i + 1 == pat.len or pat[i + 1] == '/');
                if (recursive and i + 1 < pat.len) {
                    i += 1;
                    var active = false;
                    for (text, 0..) |c, j| {
                        active = active or reachable[j];
                        if (active and c == '/') reachable[j + 1] = true;
                    }
                } else {
                    for (text, 0..) |c, j| {
                        if (reachable[j] and (recursive or c != '/')) reachable[j + 1] = true;
                    }
                }
                continue;
            }
            var set: ?Str = null;
            if (token == '\\') {
                i += 1;
                if (i == pat.len) return false;
            } else if (token == '[') {
                const start = i + 1;
                i = start;
                if (i < pat.len and (pat[i] == '!' or pat[i] == '^')) i += 1;
                if (i < pat.len and pat[i] == ']') i += 1;
                while (i < pat.len and pat[i] != ']') : (i += 1) {
                    if (classEnd(pat, i)) |end| {
                        i = end;
                        continue;
                    }
                    if (pat[i] == '\\') i += 1;
                }
                if (i >= pat.len) return false;
                set = pat[start..i];
            }
            var j = text.len;
            while (j > 0) : (j -= 1) {
                const c = text[j - 1];
                reachable[j] = reachable[j - 1] and (if (set) |p| c != '/' and m.bracket(p, c) else if (token == '?') c != '/' else m.lower(c) == m.lower(pat[i]));
            }
            reachable[0] = false;
        }
        return reachable[text.len];
    }
};
