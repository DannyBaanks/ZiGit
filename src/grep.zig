const std = @import("std");
const mem = std.mem;
const Str = []const u8;
const Ctx = @import("main.zig").Ctx;
const ci = @import("cmd_index.zig");
const State = ci.State;
const Repo = @import("repo.zig");
const refs = @import("refs.zig");
const index = @import("index.zig");
const wt = @import("worktree.zig");
const ignore = @import("ignore.zig");
const re = @import("grep_regex.zig");
const Range = re.Range;
const eq = wt.eq;
const starts = wt.starts;
const cwd = std.Io.Dir.cwd;
const fmt = @import("checkout_branch.zig").fmt;
const Kind = enum { pattern, both, either, neg, left, right };
const Token = struct { kind: Kind, text: Str = "" };
const Hit = struct { ok: bool, positive: ?Range = null, negative: ?Range = null };
const Expr = struct {
    kind: Kind,
    left: ?*Expr = null,
    right: ?*Expr = null,
    rx: ?re.Regex = null,
    fn evaluate(e: *Expr, line: Str, pos: usize) Hit {
        if (e.rx) |rx| {
            const found = rx.find(line, pos);
            return .{ .ok = found != null, .positive = found };
        }
        const x = e.left.?.evaluate(line, pos);
        if (e.kind == .neg) return .{ .ok = !x.ok, .positive = x.negative, .negative = x.positive };
        const y = e.right.?.evaluate(line, pos);
        return .{ .ok = if (e.kind == .both) x.ok and y.ok else x.ok or y.ok, .positive = Range.first(x.positive, y.positive), .negative = Range.first(x.negative, y.negative) };
    }
};
const Search = struct {
    s: *State,
    matcher: ignore.Matcher,
    mode: re.Mode = .basic,
    fold: bool = false,
    word: bool = false,
    invert: bool = false,
    numbers: bool = false,
    column: bool = false,
    filename: bool = true,
    full: bool = false,
    count: bool = false,
    list: bool = false,
    without: bool = false,
    only: bool = false,
    quiet: bool = false,
    heading: bool = false,
    gap: bool = false,
    nul: bool = false,
    cached: bool = false,
    recurse: bool = false,
    untracked: bool = false,
    no_index: bool = false,
    exclude: ?bool = null,
    text: bool = false,
    skip_binary: bool = false,
    before: usize = 0,
    after: usize = 0,
    depth: usize = std.math.maxInt(usize),
    limit: usize = std.math.maxInt(usize),
    func: bool = false,
    whole: bool = false,
    tokens: std.ArrayList(Token) = .empty,
    paths: wt.Names = .empty,
    cursor: usize = 0,
    expr: *Expr = undefined,
    found: bool = false,
    wrote: bool = false,
    revision_len: usize = 0,
    fn token(g: *Search, kind: Kind, value: Str) !void {
        try g.tokens.append(g.s.ctx.gpa, .{ .kind = kind, .text = value });
    }
    fn patterns(g: *Search, p: Str, file: bool) !void {
        var it = mem.splitScalar(u8, p, '\n');
        while (it.next()) |v| {
            if (file and v.len == 0) continue;
            try g.token(.pattern, v);
        }
    }
    fn number(value: Str) !usize {
        if (eq(value, "-1")) return std.math.maxInt(usize);
        return std.fmt.parseInt(usize, value, 10);
    }
    fn options(g: *Search, args: []const Str) ![]const Str {
        const s = g.s;
        const c = s.ctx;
        var i: usize = 0;
        var have = false;
        while (i < args.len) : (i += 1) {
            const v = args[i];
            if (eq(v, "--")) {
                if (have) break;
                i += 1;
                if (i >= args.len) return error.NoPattern;
                try g.patterns(args[i], false);
                i += 1;
                break;
            }
            const ops = std.StaticStringMap(Kind).initComptime(.{ .{ "--and", .both }, .{ "--or", .either }, .{ "--not", .neg }, .{ "(", .left }, .{ ")", .right } });
            if (ops.get(v)) |kind| {
                try g.token(kind, "");
                continue;
            }
            if (!starts(v, "-") or v.len < 2) {
                if (!have) {
                    try g.patterns(v, false);
                    i += 1;
                }
                break;
            }
            if (eq(v, "--recurse-submodules") or eq(v, "--no-recurse-submodules")) {
                g.recurse = eq(v, "--recurse-submodules");
                continue;
            }
            if (eq(v, "--cached")) {
                g.cached = true;
                continue;
            }
            if (eq(v, "--untracked")) {
                g.untracked = true;
                continue;
            }
            if (eq(v, "--no-index")) {
                g.no_index = true;
                continue;
            }
            if (eq(v, "--exclude-standard") or eq(v, "--no-exclude-standard")) {
                g.exclude = eq(v, "--exclude-standard");
                continue;
            }
            if (eq(v, "--column") or eq(v, "--no-column")) {
                g.column = eq(v, "--column");
                continue;
            }
            if (eq(v, "--no-line-number")) {
                g.numbers = false;
                continue;
            }
            if (eq(v, "--full-name")) {
                g.full = true;
                continue;
            }
            if (eq(v, "--heading")) {
                g.heading = true;
                continue;
            }
            if (eq(v, "--break")) {
                g.gap = true;
                continue;
            }
            if (eq(v, "--no-recursive")) {
                g.depth = 0;
                continue;
            }
            if (eq(v, "--no-color") or eq(v, "--color=never") or eq(v, "--no-textconv")) continue;
            if (std.ascii.isDigit(v[1])) {
                g.before = try number(v[1..]);
                g.after = g.before;
                continue;
            }
            const long = std.StaticStringMap(Str).initComptime(.{
                .{ "--line-number", "n" }, .{ "--ignore-case", "i" }, .{ "--word-regexp", "w" }, .{ "--invert-match", "v" }, .{ "--count", "c" }, .{ "--files-with-matches", "l" }, .{ "--name-only", "l" }, .{ "--files-without-match", "L" }, .{ "--null", "z" }, .{ "--only-matching", "o" }, .{ "--text", "a" }, .{ "--quiet", "q" }, .{ "--recursive", "r" }, .{ "--show-function", "p" }, .{ "--function-context", "W" }, .{ "--basic-regexp", "G" }, .{ "--extended-regexp", "E" }, .{ "--fixed-strings", "F" }, .{ "--perl-regexp", "P" }, .{ "--max-depth", "D" }, .{ "--max-count", "m" }, .{ "--context", "C" }, .{ "--before-context", "B" }, .{ "--after-context", "A" }, .{ "--threads", "T" },
            });
            const key = mem.sliceTo(v, '=');
            const opts = if (starts(v, "--")) long.get(key) orelse return error.BadOption else v[1..];
            for (opts, 0..) |opt, k| {
                switch (opt) {
                    'n' => g.numbers = true,
                    'i' => g.fold = true,
                    'w' => g.word = true,
                    'v' => g.invert = true,
                    'c' => g.count = true,
                    'l' => g.list = true,
                    'L' => g.without = true,
                    'h' => g.filename = false,
                    'H' => g.filename = true,
                    'o' => g.only = true,
                    'z' => g.nul = true,
                    'a' => g.text = true,
                    'I' => g.skip_binary = true,
                    'q' => g.quiet = true,
                    'p' => g.func = true,
                    'W' => g.whole = true,
                    'r' => g.depth = std.math.maxInt(usize),
                    'E' => g.mode = .extended,
                    'G' => g.mode = .basic,
                    'F' => g.mode = .fixed,
                    'P' => g.mode = .perl,
                    'A', 'B', 'C', 'D', 'm', 'T', 'e', 'f' => {
                        const val = if (k + 1 < opts.len) opts[k + 1 ..] else if (starts(v, "--") and key.len < v.len) v[key.len + 1 ..] else blk: {
                            i += 1;
                            if (i >= args.len) return error.MissingArgument;
                            break :blk args[i];
                        };
                        switch (opt) {
                            'e', 'f' => {
                                have = true;
                                try g.patterns(if (opt == 'e') val else if (eq(val, "-")) c.readStdin() else try cwd().readFileAlloc(c.io, val, c.gpa, .unlimited), opt == 'f');
                            },
                            'A' => g.after = try number(val),
                            'B' => g.before = try number(val),
                            'C' => {
                                g.before = try number(val);
                                g.after = g.before;
                            },
                            'D' => g.depth = try number(val),
                            'm' => g.limit = try number(val),
                            else => _ = try number(val),
                        }
                        break;
                    },
                    else => return error.BadOption,
                }
            }
        }
        return args[i..];
    }
    fn peek(g: *Search) ?Kind {
        return if (g.cursor < g.tokens.items.len) g.tokens.items[g.cursor].kind else null;
    }
    fn expression(g: *Search, precedence: u8, depth: usize) anyerror!*Expr {
        if (depth > 128) return error.InvalidExpression;
        const a = g.s.ctx.gpa;
        const kind = g.peek() orelse return error.InvalidExpression;
        const p = g.tokens.items[g.cursor].text;
        g.cursor += 1;
        var e = try a.create(Expr);
        e.* = .{ .kind = kind };
        switch (kind) {
            .pattern => e.rx = re.Regex.compile(a, p, g.mode, g.fold, g.word) catch return g.s.fatal("command line, '{s}': Invalid regular expression", .{p}),
            .neg => e.left = try g.expression(3, depth + 1),
            .left => {
                e = try g.expression(1, depth + 1);
                if (g.peek() != .right) return error.InvalidExpression;
                g.cursor += 1;
            },
            else => return error.InvalidExpression,
        }
        while (g.peek()) |op| {
            const pr: u8 = if (op == .both) 2 else 1;
            if (op == .right or pr < precedence) break;
            if (op == .both or op == .either) g.cursor += 1;
            const parent = try a.create(Expr);
            parent.* = .{ .kind = if (op == .both) .both else .either, .left = e, .right = try g.expression(pr + 1, depth + 1) };
            e = parent;
        }
        return e;
    }
    fn selected(g: *Search, name: Str) !bool {
        if (g.paths.items.len == 0) return starts(name, g.s.prefix) and mem.countScalar(u8, name[g.s.prefix.len..], '/') <= g.depth;
        for (g.paths.items) |raw| {
            const spec = mem.trimEnd(u8, raw, "/");
            if (eq(spec, name)) return true;
            if (wt.below(name, spec) and mem.countScalar(u8, name[spec.len + @as(usize, @intFromBool(spec.len > 0)) ..], '/') <= g.depth) return true;
            if (mem.indexOfAny(u8, spec, "*?[") != null) {
                if (try g.matcher.glob(spec, name)) return true;
                if (mem.indexOfScalar(u8, spec, '/') == null and try g.matcher.glob(spec, std.fs.path.basename(name))) return true;
            }
        }
        return false;
    }
    fn walk(g: *Search, names: *wt.Names, base: Str) anyerror!void {
        const s = g.s;
        const a = s.ctx.gpa;
        const io = s.ctx.io;
        var dir = try cwd().openDir(io, try s.workPath(base), .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |item| {
            if (eq(item.name, ".git")) continue;
            const name = fmt(s, "{s}{s}", .{ base, item.name });
            const directory = item.kind == .directory;
            if (g.exclude orelse !g.no_index) {
                if (try g.matcher.one(name, directory)) |rule| if (!rule.negative) continue;
            }
            if (directory) try g.walk(names, fmt(s, "{s}/", .{name})) else if (item.kind == .file and s.idx.find(name) == null) try names.append(a, name);
        }
    }
    fn search(g: *Search, rev: ?Str) !void {
        const s = g.s;
        const c = s.ctx;
        var names: wt.Names = .empty;
        if (rev) |v| s.idx = try @import("cmd_checkout.zig").tree(s, v) else if (!g.no_index) try @import("cmd_wt.zig").loadIndex(s, c.env.get("GIT_INDEX_FILE") orelse fmt(s, "{s}/index", .{s.repo.path}));
        const store = @import("sub_store.zig");
        var sources = store.Sources{ .revision = rev != null };
        defer sources.deinit();
        if (g.recurse and !g.no_index) try store.expand(s, &sources);
        for (s.idx.entries.items) |e| {
            if (e.stat.mode & 0o170000 != 0o100000 or (g.cached and e.flags & index.intent != 0)) continue;
            if (names.items.len > 0 and eq(names.items[names.items.len - 1], e.path)) continue;
            try names.append(c.gpa, e.path);
        }
        sources.prepareLookup(s);
        if (g.no_index or g.untracked) {
            try g.walk(&names, "");
            mem.sort(Str, names.items, {}, wt.less);
        }
        for (names.items) |name| {
            if (!try g.selected(name)) continue;
            const entry = s.idx.find(name);
            const blob = rev != null or g.cached or (entry != null and entry.?.flags & (index.skip | index.assume) != 0);
            if (blob and (entry == null or entry.?.stage != 0 or entry.?.flags & index.intent != 0)) continue;
            if (!blob) {
                const st = (s.stat(name, entry) catch continue) orelse continue;
                if (st.mode & 0o170000 != 0o100000) continue;
            }
            const data = if (blob) try sources.blob(s, entry.?) else cwd().readFileAlloc(c.io, try s.workPath(name), std.heap.page_allocator, .unlimited) catch continue;
            defer if (!blob) std.heap.page_allocator.free(data);
            const relative = if (g.full) name else if (starts(name, s.prefix)) name[s.prefix.len..] else try std.fs.path.relative(c.gpa, s.root, c.env, s.prefix, name);
            g.revision_len = if (rev) |v| v.len + 1 else 0;
            const label = if (rev) |v| fmt(s, "{s}:{s}", .{ v, relative }) else relative;
            try g.process(label, data);
            if (g.quiet and g.found) return;
        }
    }
    fn printName(g: *Search, name: Str, sep: u8) !void {
        const out = g.s.ctx.out;
        try out.writeAll(name[0..g.revision_len]);
        if (g.nul) try out.writeAll(name[g.revision_len..]) else try ci.quoted(out, name[g.revision_len..], ci.enabled(g.s.cfg.get("core", "quotePath"), true));
        try out.writeByte(if (g.nul) 0 else sep);
    }
    fn function(line: Str) bool {
        return line.len > 0 and (std.ascii.isAlphabetic(line[0]) or line[0] == '_' or line[0] == '$');
    }
    const Line = struct { data: Str, kind: u8 = 0, range: ?Range = null };
    fn process(g: *Search, name: Str, data: Str) !void {
        const binary = !g.text and mem.indexOfScalar(u8, data[0..@min(data.len, 8000)], 0) != null;
        if (binary and g.skip_binary) return;
        const out = g.s.ctx.out;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var lines: std.ArrayList(Line) = .empty;
        var it = mem.splitScalar(u8, data, '\n');
        var count: usize = 0;
        while (it.next()) |line| {
            if (it.peek() == null and line.len == 0) break;
            const hit = g.expr.evaluate(line, 0);
            const ok = hit.ok != g.invert and count < g.limit;
            if (ok) count += 1;
            try lines.append(arena.allocator(), .{ .data = line, .kind = if (ok) ':' else 0, .range = if (g.invert) hit.negative else hit.positive });
            if (ok and (g.list or g.without or g.quiet or binary)) break;
        }
        if ((count == 0) != g.without) return;
        g.found = true;
        if (g.quiet) return;
        if (g.list or g.without) return g.printName(name, '\n');
        if (g.count) {
            if (g.filename) try g.printName(name, ':');
            return out.print("{d}\n", .{count});
        }
        if (binary) return out.print("Binary file {s} matches\n", .{name});
        const rows = lines.items;
        for (rows, 0..) |row, i| {
            if (row.kind != ':') continue;
            var start = i -| g.before;
            var end = @min(rows.len, (i + 1) +| g.after);
            if (g.func or g.whole) {
                var j = i;
                if (g.func and !g.whole and j > 0) j -= 1;
                while (j > 0 and !function(rows[j].data)) j -= 1;
                if (function(rows[j].data) and rows[j].kind != ':') rows[j].kind = '=';
                if (g.whole) {
                    while (j > 0 and rows[j - 1].data.len != 0 and !function(rows[j - 1].data) and (starts(rows[j - 1].data, "#") or starts(rows[j - 1].data, "//"))) j -= 1;
                    start = @min(start, j);
                    var k = i + 1;
                    while (k < rows.len and !function(rows[k].data)) k += 1;
                    while (k > i + 1 and rows[k - 1].data.len == 0) k -= 1;
                    end = @max(end, k);
                }
            }
            for (rows[start..end]) |*r| if (r.kind == 0) {
                r.kind = '-';
            };
        }
        const context = g.before != 0 or g.after != 0 or g.whole;
        if (g.wrote) {
            if (g.gap) try out.writeByte('\n') else if (context) try out.writeAll("--\n");
        }
        g.wrote = true;
        if (g.heading and g.filename) try g.printName(name, '\n');
        var previous: ?usize = null;
        for (rows, 0..) |row, i| {
            if (row.kind == 0) continue;
            if (context and previous != null and i > previous.? + 1) try out.writeAll("--\n");
            previous = i;
            const sep = if (g.nul) 0 else row.kind;
            var range = row.range;
            var first = true;
            while (true) {
                if (g.only and !g.invert and (range == null or range.?.end == range.?.start)) break;
                if (g.filename and !g.heading) try g.printName(name, row.kind);
                if (g.numbers) try out.print("{d}{c}", .{ i + 1, sep });
                if (g.column and row.kind == ':') try out.print("{d}{c}", .{ if (range) |r| r.start + @as(usize, @intFromBool(first)) else 1, sep });
                if (!g.only or g.invert) {
                    try out.print("{s}\n", .{row.data});
                    break;
                }
                const r = range.?;
                try out.print("{s}\n", .{row.data[r.start..r.end]});
                if (r.end == row.data.len) break;
                first = false;
                range = g.expr.evaluate(row.data, r.end).positive;
            }
        }
    }
};
fn execute(c: *Ctx, args: []const Str) !bool {
    const here = try std.process.currentPathAlloc(c.io, c.gpa);
    var failure: Repo.OpenFailure = .{};
    var opened: ?Repo.Repo = Repo.open(c.io, c.gpa, c.env, &failure) catch null;
    const cfg = try @import("cmd_config.zig").read(c, if (opened) |*r| r else null);
    // The directory-only walker never consults the object store.
    var outside = Repo.Repo{ .io = c.io, .gpa = c.gpa, .path = try std.fs.path.join(c.gpa, &.{ here, ".git" }), .dir = cwd(), .algo = .sha1, .pack_cache = undefined };
    var s = if (opened) |*r| try ci.initState(c, r, here) else State{ .ctx = c, .repo = &outside, .root = here, .prefix = "", .cfg = cfg };
    s.cfg = cfg;
    var g = Search{ .s = &s, .matcher = try ignore.Matcher.init(&s) };
    g.recurse = ci.enabled(cfg.get("submodule", "recurse"), false);
    g.numbers = ci.enabled(cfg.get("grep", "linenumber"), false);
    g.column = ci.enabled(cfg.get("grep", "column"), false);
    const mode = cfg.get("grep", "patterntype") orelse "default";
    g.mode = if (eq(mode, "default")) if (ci.enabled(cfg.get("grep", "extendedregexp"), false)) .extended else .basic else std.meta.stringToEnum(re.Mode, mode) orelse return s.fatal("bad grep.patternType argument: {s}", .{mode});
    var rest = try g.options(args);
    if (opened == null and !g.no_index) {
        if (!ci.enabled(cfg.get("grep", "fallbacktonoindex"), false)) _ = c.openRepo();
        g.no_index = true;
    }
    if (g.no_index) {
        s.root = here;
        s.prefix = "";
    }
    if (g.recurse and g.untracked) return s.fatal("--untracked not supported with --recurse-submodules", .{});
    if (g.no_index and g.untracked) return s.fatal("options '--no-index' and '--untracked' cannot be used together", .{});
    if (g.cached and (g.no_index or g.untracked)) return error.InvalidOptions;
    if (g.tokens.items.len == 0) return s.fatal("no pattern given", .{});
    g.expr = try g.expression(1, 0);
    if (g.peek() != null) return error.InvalidExpression;
    var revs: wt.Names = .empty;
    const separator = for (rest, 0..) |v, i| {
        if (eq(v, "--")) break i;
    } else null;
    if (separator != null and separator.? != 0 and (g.no_index or g.untracked)) return s.fatal("option cannot be used with revs", .{});
    while (rest.len != 0 and !eq(rest[0], "--")) {
        const v = rest[0];
        if (starts(v, "-")) return s.fatal("option '{s}' must come before non-option arguments", .{v});
        if (g.no_index or g.untracked) break;
        _ = refs.resolve(s.repo, v, null) catch break;
        try revs.append(c.gpa, v);
        rest = rest[1..];
    }
    if (rest.len > 0 and eq(rest[0], "--")) rest = rest[1..] else if (separator != null) return error.BadRevision;
    for (rest) |v| {
        if (g.no_index and (eq(v, "..") or starts(v, "../"))) {
            cwd().access(c.io, v, .{}) catch return s.fatal("{s}: no such path in the working tree.\nUse 'git <command> -- <path>...' to specify paths that do not exist locally.", .{v});
            return s.fatal("{s}: '{s}' is outside the directory tree at '{s}'", .{ v, v, here });
        }
        try g.paths.append(c.gpa, try s.normalize(v));
    }
    if (revs.items.len == 0) try g.search(null) else for (revs.items) |v| try g.search(v);
    return g.found;
}
pub fn run(c: *Ctx, args: []const Str) void {
    const found = execute(c, args) catch |e| switch (e) {
        error.Reported => c.exit(128),
        else => c.die("grep: {t}", .{e}),
    };
    c.exit(if (found) 0 else 1);
}
