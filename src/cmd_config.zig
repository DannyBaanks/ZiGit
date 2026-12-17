//! Command-line config selection, typed conversion and presentation.
//! All command data lives in main's invocation arena.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const cfg = @import("config.zig");
const repo = @import("repo.zig");
const Regex = @import("config_regex.zig").Regex;
const Str = []const u8;
const cwd = std.Io.Dir.cwd;
const path = std.fs.path;
const Action = enum { get, all, regexp, list, set, add, replace, unset, unset_all, rename, remove };
const Scope = enum { system, global, local, worktree, command };
const Type = enum { raw, boolean, int, mixed, path };
const Source = struct {
    file: ?Str = null,
    scope: Scope = .command,
};
pub const Filter = struct {
    fixed: ?Str = null,
    re: ?Regex = null,
    negate: bool = false,

    pub fn matches(f: Filter, value: Str) bool {
        if (f.fixed) |s| return eq(s, value);
        if (f.re) |re| return re.matches(value) != f.negate;
        return true;
    }
};
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}

pub fn run(ctx: *Ctx, args: []const [:0]const u8) void {
    var cmd: Command = .{ .ctx = ctx, .a = ctx.gpa };
    const code = cmd.execute(args) catch |err| switch (err) {
        error.Reported => cmd.status,
        error.OutOfMemory => ctx.die("out of memory", .{}),
        else => ctx.die("config: {t}", .{err}),
    };
    ctx.exit(code);
}

/// Combined read for porcelain commands, using the same includes and precedence.
/// With no repository (init), do not discover an enclosing repository.
pub fn read(ctx: *Ctx, local: ?*const repo.Repo) !cfg.Config {
    var result: cfg.Config = .{};
    var c: Command = .{ .ctx = ctx, .a = ctx.gpa, .collect = &result };
    if (local) |r| c.local = try path.join(c.a, &.{ r.path, "config" });
    _ = try c.execute(&.{"--list"});
    return result;
}

/// Reuse the config editor when relocating a symlinked repository.
pub fn setFile(ctx: *Ctx, file: Str, key: [:0]const u8, value: Str) !void {
    var c: Command = .{ .ctx = ctx, .a = ctx.gpa, .action = .set, .key = key, .result = .init(ctx.gpa) };
    if (try c.edit(file, &.{ key, try ctx.gpa.dupeZ(u8, value) }) != 0) return error.Reported;
}

/// Ordered scopes as `config --list`, for a repository given by its git dir.
pub fn effective(ctx: *Ctx, git_dir: Str) !cfg.Config {
    var result: cfg.Config = .{};
    var c: Command = .{ .ctx = ctx, .a = ctx.gpa, .collect = &result };
    c.local = try path.join(c.a, &.{ git_dir, "config" });
    _ = try c.execute(&.{"--list"});
    return result;
}

const Command = struct {
    collect: ?*cfg.Config = null,
    ctx: *Ctx,
    a: std.mem.Allocator,
    status: u8 = 0,
    action: Action = .get,
    kind: Type = .raw,
    selected: ?Scope = null,
    file: ?Str = null,
    includes: ?bool = null,
    scanning: bool = false,
    urls: ?cfg.Config = null,
    from_url: bool = false,
    origin: bool = false,
    scope: bool = false,
    names: bool = false,
    nul: bool = false,
    fallback: ?Str = null,
    key: Str = "",
    key_re: ?Regex = null,
    filter: Filter = .{},
    fixed: bool = false,
    found: bool = false,
    result: std.Io.Writer.Allocating = undefined,
    local: ?Str = null,
    prefix: Str = "",
    per_tree: bool = false,
    worktree: ?Str = null,

    fn fail(c: *Command, code: u8, comptime fmt: Str, args: anytype) error{Reported} {
        c.status = code;
        c.ctx.err.print(fmt ++ "\n", args) catch {};
        return error.Reported;
    }
    fn usage(c: *Command, msg: Str) error{Reported} {
        return c.fail(129, "error: {s}\nusage: git config [<options>]", .{msg});
    }
    fn fmtAlloc(c: *Command, comptime fmt: Str, args: anytype) !Str {
        return std.fmt.allocPrint(c.a, fmt, args);
    }
    fn env(c: *Command, name: Str) ?Str {
        return c.ctx.env.get(name);
    }
    fn exists(c: *Command, file: Str) bool {
        cwd().access(c.ctx.io, file, .{}) catch return false;
        return true;
    }

    fn options(c: *Command, args: []const [:0]const u8) ![]const [:0]const u8 {
        var action: ?Action = null;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const opt = args[i];
            if (eq(opt, "--")) {
                i += 1;
                break;
            }
            if (opt.len < 2 or opt[0] != '-') break;
            const cut = std.mem.indexOfScalar(u8, opt, '=') orelse opt.len;
            const flag = opt[0..cut];
            if (eq(flag, "--file") or eq(flag, "-f") or eq(flag, "--default") or eq(flag, "--type") or starts(opt, "-f")) {
                const val = if (starts(opt, "-f") and opt.len > 2) opt[2..] else if (cut < opt.len) opt[cut + 1 ..] else blk: {
                    i += 1;
                    if (i == args.len) return c.usage("missing option argument");
                    break :blk args[i];
                };
                if (eq(flag, "--type")) try c.setType(val) else if (eq(flag, "--default")) c.fallback = val else {
                    try c.select(.command);
                    c.file = val;
                }
                continue;
            }
            if (cut != opt.len) return c.usage("unexpected option value");
            if (eq(opt, "--local") or eq(opt, "--worktree")) {
                try c.select(.local);
                c.per_tree = eq(opt, "--worktree");
            } else if (eq(opt, "--global")) {
                try c.select(.global);
            } else if (eq(opt, "--system")) {
                try c.select(.system);
            } else if (eq(opt, "--null") or eq(opt, "-z")) {
                c.nul = true;
            } else if (eq(opt, "--name-only")) {
                c.names = true;
            } else if (eq(opt, "--show-origin")) {
                c.origin = true;
            } else if (eq(opt, "--show-scope")) {
                c.scope = true;
            } else if (eq(opt, "--includes") or eq(opt, "--no-includes")) {
                c.includes = eq(opt, "--includes");
            } else if (eq(opt, "--fixed-value")) {
                c.fixed = true;
            } else if (eq(opt, "--no-type")) {
                c.kind = .raw;
            } else if (eq(opt, "--bool") or eq(opt, "--int") or eq(opt, "--bool-or-int") or eq(opt, "--path")) {
                try c.setType(opt[2..]);
            } else {
                if (action != null) return c.usage("only one action at a time");
                if (eq(opt, "-zl") or eq(opt, "-lz")) c.nul = true;
                const actions = std.StaticStringMap(Action).initComptime(.{
                    .{ "--get", .get },               .{ "--get-all", .all },         .{ "--get-regexp", .regexp },
                    .{ "--list", .list },             .{ "-l", .list },               .{ "-lz", .list },
                    .{ "-zl", .list },                .{ "--add", .add },             .{ "--replace-all", .replace },
                    .{ "--unset", .unset },           .{ "--unset-all", .unset_all }, .{ "--rename-section", .rename },
                    .{ "--remove-section", .remove },
                });
                action = actions.get(opt) orelse return c.usage("unknown option");
            }
        }
        const rest = args[i..];
        const n = rest.len;
        c.action = action orelse if (n > 1) .set else .get;
        const valid = switch (c.action) {
            .list => n == 0,
            .get, .all, .regexp, .unset, .unset_all => n == 1 or n == 2,
            .remove => n == 1,
            .rename, .add => n == 2,
            .replace, .set => n == 2 or n == 3,
        };
        if (!valid) return c.usage("wrong number of arguments");
        if (c.names and c.action != .list and c.action != .regexp) return c.usage("--name-only is only applicable to --list or --get-regexp");
        if (c.fallback != null and c.action != .get) return c.usage("--default is only applicable to --get");
        if (c.collect == null and c.selected == null) if (c.env("GIT_CONFIG")) |f| {
            c.file = f;
            c.selected = .command;
        };
        return rest;
    }

    fn select(c: *Command, s: Scope) !void {
        if (c.selected != null) return c.usage("only one config file at a time");
        c.selected = s;
    }
    fn setType(c: *Command, t: Str) !void {
        const next: Type = if (eq(t, "bool")) .boolean else if (eq(t, "int")) .int else if (eq(t, "bool-or-int")) .mixed else if (eq(t, "path")) .path else return c.fail(128, "fatal: unrecognized --type argument, {s}", .{t});
        if (c.kind != .raw and c.kind != next) return c.usage("only one type at a time");
        c.kind = next;
    }
    fn canonical(c: *Command, key: Str, write: bool) !Str {
        const first = std.mem.indexOfScalar(u8, key, '.') orelse 0;
        const last = std.mem.lastIndexOfScalar(u8, key, '.') orelse 0;
        if (last == 0) return c.fail(if (write) 2 else 1, "error: key does not contain a section: {s}", .{key});
        if (last + 1 == key.len) return c.fail(if (write) 2 else 1, "error: key does not contain variable name: {s}", .{key});
        const normalized = try c.a.dupe(u8, key);
        for (normalized, 0..) |*ch, j| {
            if (j >= first and j <= last and ch.* != '\n') continue;
            if (!cfg.nameChar(ch.*) or (j == last + 1 and !std.ascii.isAlphabetic(ch.*))) return c.fail(1, "error: invalid key: {s}", .{key});
            ch.* = std.ascii.toLower(ch.*);
        }
        return normalized;
    }
    fn patterns(c: *Command, rest: []const [:0]const u8, write: bool) !void {
        if (c.action == .regexp) {
            const pat = try c.a.dupe(u8, rest[0]);
            const first = std.mem.indexOfScalar(u8, pat, '.') orelse pat.len;
            const last = std.mem.lastIndexOfScalar(u8, pat, '.') orelse 0;
            for (pat, 0..) |*ch, j| if (j < first or j > last) {
                ch.* = std.ascii.toLower(ch.*);
            };
            c.key_re = Regex.compile(c.a, pat) catch return c.fail(6, "error: invalid key pattern: {s}", .{rest[0]});
        } else if (c.action != .list and c.action != .rename and c.action != .remove) c.key = try c.canonical(rest[0], write);
        const has = switch (c.action) {
            .get, .all, .regexp, .unset, .unset_all => rest.len == 2,
            .set, .replace => rest.len == 3,
            else => false,
        };
        if (has) {
            const pattern = rest[rest.len - 1];
            if (c.fixed) c.filter.fixed = pattern else {
                c.filter.negate = starts(pattern, "!");
                const p = pattern[@intFromBool(c.filter.negate)..];
                c.filter.re = Regex.compile(c.a, p) catch return c.fail(6, "error: invalid pattern: {s}", .{p});
            }
        } else if (c.fixed) return c.usage("--fixed-value only applies with a value-pattern");
    }

    fn discover(c: *Command) !void {
        const here = try std.process.currentPathAlloc(c.ctx.io, c.a);
        if (c.local == null) {
            if (c.env("GIT_DIR")) |d| {
                if (c.exists(try path.join(c.a, &.{ d, "HEAD" }))) c.local = try path.join(c.a, &.{ d, "config" });
            } else if (repo.discover(c.ctx.io, c.a, here, c.env("GIT_CEILING_DIRECTORIES"))) |d| {
                const root = path.dirname(d) orelse "/";
                if (eq(path.basename(d), ".git")) {
                    c.local = ".git/config";
                    if (here.len > root.len) {
                        c.prefix = here[root.len + 1 ..];
                        c.local = try path.join(c.a, &.{ d, "config" });
                    }
                } else c.local = if (eq(here, d)) "config" else try path.join(c.a, &.{ d, "config" });
            } else |_| {}
        }
        const private = c.local orelse "";
        if (c.local) |file| {
            const admin = path.dirname(file) orelse ".";
            if (cwd().readFileAlloc(c.ctx.io, try path.join(c.a, &.{ admin, "commondir" }), c.a, .limited(4096))) |data| {
                c.local = try path.resolve(c.a, &.{ admin, std.mem.trimEnd(u8, data, "\r\n"), "config" });
            } else |_| {}
        }
        if (c.local != null) if (c.env("GIT_COMMON_DIR")) |d| {
            c.local = try path.join(c.a, &.{ d, "config" });
        };
        if (c.local) |f| {
            if (cwd().readFileAlloc(c.ctx.io, f, c.a, .unlimited)) |bytes| {
                var conf = try cfg.parsePrefix(c.a, bytes);
                defer conf.deinit(c.a);
                if (conf.bad_line) |line| return c.badLine(.{ .file = c.display(f) }, line);
                if (conf.get("extensions", "worktreeconfig")) |v| {
                    if (cfg.boolWord(v) orelse eq(v, "1")) c.worktree = try c.fmtAlloc("{s}.worktree", .{private});
                }
            } else |_| {}
            if (c.per_tree and c.worktree == null and c.exists(try path.join(c.a, &.{ path.dirname(f) orelse ".", "worktrees" }))) return c.fail(128, "fatal: --worktree cannot be used with multiple working trees unless the config\nextension worktreeConfig is enabled. Please read \"CONFIGURATION FILE\"\nsection in \"git help worktree\" for details", .{});
        } else if (c.selected == .local) return c.fail(128, "fatal: {s} can only be used inside a git repository", .{if (c.per_tree) "--worktree" else "--local"});
    }
    fn display(c: *Command, file: Str) Str {
        if (c.prefix.len != 0 and eq(file, c.local.?)) return ".git/config";
        return file;
    }

    fn execute(c: *Command, args: []const [:0]const u8) !u8 {
        const rest = try c.options(args);
        if (c.collect == null or (c.local != null and !c.scanning)) try c.discover();
        const write = switch (c.action) {
            .get, .all, .regexp, .list => false,
            else => true,
        };
        if (write and c.origin) return c.usage("--show-origin is only applicable to --get, --get-all, --get-regexp, and --list");
        try c.patterns(rest, write);
        const system = c.env("GIT_CONFIG_SYSTEM") orelse "/etc/gitconfig";
        const home = c.env("HOME");
        const explicit = c.env("GIT_CONFIG_GLOBAL");
        const global = explicit orelse if (home) |h| try path.join(c.a, &.{ h, ".gitconfig" }) else null;
        const xdg: ?Str = if (explicit != null) null else if (c.env("XDG_CONFIG_HOME")) |x| try path.join(c.a, &.{ x, "git/config" }) else if (home) |h| try path.join(c.a, &.{ h, ".config/git/config" }) else null;
        c.result = .init(c.a);
        if (c.selected != null or write) {
            const scope = c.selected orelse .local;
            const file = switch (scope) {
                .worktree => unreachable,
                .local => if (c.per_tree and c.worktree != null) c.worktree.? else c.local orelse return c.fail(128, "fatal: not in a git directory", .{}),
                .system => system,
                .global => if (xdg != null and c.exists(xdg.?) and (global == null or !c.exists(global.?))) xdg.? else global orelse return c.fail(128, "fatal: $HOME not set", .{}),
                .command => c.file.?,
            };
            if (write) {
                if (eq(file, "-")) return c.fail(128, "fatal: writing to stdin is not supported", .{});
                return c.edit(file, rest);
            }
            try c.load(.{ .file = file, .scope = scope }, 0);
        } else {
            const no_system = c.env("GIT_CONFIG_NOSYSTEM") orelse "false";
            if (!(cfg.boolWord(no_system) orelse !eq(no_system, "0"))) try c.load(.{ .file = system, .scope = .system }, 0);
            if (xdg) |x| try c.load(.{ .file = x, .scope = .global }, 0);
            if (global) |g| try c.load(.{ .file = g, .scope = .global }, 0);
            if (c.local) |f| try c.load(.{ .file = f, .scope = .local }, 0);
            if (c.worktree) |f| try c.load(.{ .file = f, .scope = .worktree }, 0);
            try c.environment();
        }
        if (!c.found) if (c.fallback) |v| {
            c.filter = .{};
            try c.record(.{}, c.key, v, 0);
        };
        try c.ctx.out.writeAll(c.result.written());
        return if (c.found or c.action == .list) 0 else 1;
    }

    fn badLine(c: *Command, src: Source, line: usize) error{Reported} {
        if (eq(src.file.?, "-")) return c.fail(128, "fatal: bad config line {d} in standard input", .{line});
        return c.fail(128, "fatal: bad config line {d} in file {s}", .{ line, src.file.? });
    }

    fn include(c: *Command, e: cfg.Entry, file: Str) anyerror!bool {
        if (eq(e.name, "include.path")) return true;
        if (!starts(e.section, "includeif.") or !eq(e.key, "path")) return false;
        const cond = e.section["includeif.".len..];
        const cli = @import("cli_config.zig");
        if (starts(cond, cli.url_prefix)) {
            if (c.scanning) return false;
            // Look ahead without processing URL-selected files as URL sources.
            if (c.urls == null) {
                var all: cfg.Config = .{};
                var scan: Command = .{ .ctx = c.ctx, .a = c.a, .collect = &all, .local = c.local, .worktree = c.worktree, .scanning = true };
                _ = try scan.execute(&.{"--list"});
                c.urls = all;
            }
            c.from_url = true;
        }
        return cli.condition(c.ctx, c.local, file, cond, c.urls);
    }
    fn load(c: *Command, source: Source, depth: usize) anyerror!void {
        const f = source.file.?;
        const stdin = eq(f, "-") and depth == 0;
        var src = source;
        src.file = c.display(f);
        if (source.scope == .command and c.prefix.len != 0 and !stdin and !path.isAbsolute(f)) src.file = try path.join(c.a, &.{ c.prefix, f });
        if (source.scope == .local and c.prefix.len != 0 and depth > 0) {
            const root = path.dirname(path.dirname(c.local.?).?).?;
            if (f.len > root.len and starts(f, root) and f[root.len] == '/') src.file = f[root.len + 1 ..];
        }
        const text = if (stdin) c.ctx.readStdin() else cwd().readFileAlloc(c.ctx.io, f, c.a, .unlimited) catch |err| {
            if (depth == 0 and c.selected != null and c.action == .list) return c.fail(128, "fatal: unable to read config file '{s}': {s}", .{ src.file.?, reason(err) });
            return;
        };
        const conf = try cfg.parsePrefix(c.a, text);
        for (conf.entries.items) |e| {
            const prev = c.from_url;
            defer c.from_url = prev;
            if (prev and starts(e.section, "remote.") and eq(e.key, "url")) return c.fail(128, "fatal: remote URLs cannot be configured in file directly or indirectly included by includeIf.hasconfig:remote.*.url", .{});
            try c.record(src, e.name, if (e.implicit) null else e.value, e.line);
            if ((c.includes orelse (c.selected == null or stdin)) and try c.include(e, f)) {
                if (e.implicit) {
                    try c.ctx.err.writeAll("error: missing value for 'include.path'\n");
                    return c.badLine(src, e.line);
                }
                const expanded = try c.expand(e.value);
                const target = if (path.isAbsolute(expanded)) expanded else if (stdin) return c.fail(128, "error: relative config includes must come from files\nfatal: bad config line {d} in standard input", .{e.line}) else if (path.dirname(f)) |dir| try path.join(c.a, &.{ dir, expanded }) else expanded;
                if (depth >= 10) return c.fail(128, "fatal: exceeded maximum include depth (10) while including\n\t{s}\nfrom\n\t{s}\nThis might be due to circular includes.", .{ target, f });
                try c.load(.{ .scope = src.scope, .file = target }, depth + 1);
            }
        }
        if (conf.bad_line) |line| return c.badLine(src, line);
    }

    fn environment(c: *Command) !void {
        const count = c.env("GIT_CONFIG_COUNT") orelse "";
        if (count.len != 0) {
            const n = std.fmt.parseInt(usize, count, 10) catch return c.fail(128, "error: bogus count in GIT_CONFIG_COUNT\nfatal: unable to parse command-line config", .{});
            if (n > std.math.maxInt(i32)) return c.fail(128, "error: too many entries in GIT_CONFIG_COUNT\nfatal: unable to parse command-line config", .{});
            for (0..n) |i| {
                const k = c.env(try c.fmtAlloc("GIT_CONFIG_KEY_{d}", .{i})) orelse return c.fail(128, "error: missing config key GIT_CONFIG_KEY_{d}\nfatal: unable to parse command-line config", .{i});
                const v = c.env(try c.fmtAlloc("GIT_CONFIG_VALUE_{d}", .{i})) orelse return c.fail(128, "error: missing config value GIT_CONFIG_VALUE_{d}\nfatal: unable to parse command-line config", .{i});
                try c.parameter(k, v);
            }
        }
        var raw = std.mem.trimStart(u8, c.env("GIT_CONFIG_PARAMETERS") orelse "", &std.ascii.whitespace);
        while (raw.len > 0) {
            const p = @import("cli_config.zig").next(c.a, &raw) catch return c.fail(128, "error: bogus format in GIT_CONFIG_PARAMETERS\nfatal: unable to parse command-line config", .{});
            try c.parameter(p.key, p.value);
        }
    }
    fn parameter(c: *Command, k: Str, v: ?Str) !void {
        const key = c.canonical(k, false) catch return c.fail(128, "fatal: unable to parse command-line config", .{});
        try c.record(.{}, key, v, 0);
        if (eq(key, "include.path") and v != null) {
            const file = try c.expand(v.?);
            if (!path.isAbsolute(file)) return c.fail(128, "error: relative config includes must come from files\nfatal: unable to parse command-line config", .{});
            try c.load(.{ .file = file, .scope = .command }, 1);
        }
    }
    fn expand(c: *Command, v: Str) !Str {
        if (!starts(v, "~")) return v;
        const slash = std.mem.indexOfScalar(u8, v, '/') orelse v.len;
        const user = v[1..slash];
        var home: ?Str = if (user.len == 0) c.env("HOME") else null;
        if (user.len != 0) {
            const db = cwd().readFileAlloc(c.ctx.io, "/etc/passwd", c.a, .limited(4 << 20)) catch "";
            var lines = std.mem.tokenizeScalar(u8, db, '\n');
            while (lines.next()) |line| {
                var fields = std.mem.splitScalar(u8, line, ':');
                if (!eq(fields.next().?, user)) continue;
                for (0..4) |_| _ = fields.next();
                home = fields.next();
                break;
            }
        }
        return c.fmtAlloc("{s}{s}", .{ home orelse return c.fail(128, "fatal: failed to expand user dir in: '{s}'", .{v}), v[slash..] });
    }

    fn convert(c: *Command, src: Source, key: Str, value: ?Str, line: usize, writing: bool) !?Str {
        const v = value orelse "";
        switch (c.kind) {
            .raw => return value,
            .path => {
                if (writing) return v;
                if (value == null) {
                    try c.ctx.err.print("error: missing value for '{s}'\n", .{key});
                    return c.badLine(src, line);
                }
                return try c.expand(v);
            },
            .boolean, .mixed => {
                if (value == null) return "true";
                if (cfg.boolWord(v)) |b| return if (b) "true" else "false";
            },
            .int => {},
        }
        const num: i64 = parseNumber(c.kind, v) catch |err| {
            if (c.kind == .boolean) return c.fail(128, "fatal: bad boolean config value '{s}' for '{s}'", .{ v, key });
            const loc: Str = if (src.file) |f| if (eq(f, "-")) " in standard input" else try c.fmtAlloc(" in file {s}", .{f}) else "";
            return c.fail(128, "fatal: bad numeric config value '{s}' for '{s}'{s}: {s}", .{ v, key, loc, if (err == error.Overflow) "out of range" else "invalid unit" });
        };
        if (c.kind == .boolean) return if (num == 0) "false" else "true";
        return try c.fmtAlloc("{d}", .{num});
    }

    fn record(c: *Command, src: Source, key: Str, value: ?Str, line: usize) !void {
        if (c.collect) |dest| {
            const dot = std.mem.lastIndexOfScalar(u8, key, '.') orelse return;
            return dest.entries.append(c.a, .{
                .section = key[0..dot],
                .key = key[dot + 1 ..],
                .name = key,
                .value = value orelse "true",
                .implicit = value == null,
                .line = line,
                .start = 0,
                .end = 0,
            });
        }
        if (c.key_re) |re| {
            if (!re.matches(key)) return;
        } else if (c.action != .list and !eq(c.key, key)) return;
        if (!c.filter.matches(value orelse "")) return;
        const v = if (c.action == .list or c.names) value else try c.convert(src, key, value, line, false);
        c.found = true;
        if (c.action == .get) c.result.writer.end = 0;
        const out = if (c.action == .list) c.ctx.out else &c.result.writer;
        const sep: u8 = if (c.nul) 0 else '\t';
        if (c.scope) try out.print("{s}{c}", .{ @tagName(src.scope), sep });
        if (c.origin) {
            if (src.file) |f| {
                if (eq(f, "-")) try out.writeAll("standard input:") else {
                    try out.writeAll("file:");
                    try originName(out, f, c.nul);
                }
            } else try out.writeAll("command line:");
            try out.writeByte(sep);
        }
        if (c.action == .regexp or c.action == .list) {
            try out.writeAll(key);
            if (!c.names and v != null) try out.writeByte(if (c.nul) '\n' else if (c.action == .list) '=' else ' ');
        }
        if (!c.names) try out.writeAll(v orelse "");
        try out.writeByte(if (c.nul) 0 else '\n');
    }
    fn resolveTarget(c: *Command, file: Str) !Str {
        var target = file;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        for (0..40) |_| {
            const n = cwd().readLink(c.ctx.io, target, &buf) catch |err| switch (err) {
                error.NotLink, error.FileNotFound => return target,
                else => return err,
            };
            const link = buf[0..n];
            target = if (path.isAbsolute(link)) try c.a.dupe(u8, link) else try path.join(c.a, &.{ path.dirname(target) orelse "", link });
        }
        return error.SymLinkLoop;
    }

    fn edit(c: *Command, file: Str, args: []const [:0]const u8) !u8 {
        const editor = @import("config_edit.zig");
        const value = switch (c.action) {
            .set, .add, .replace => try c.convert(.{}, args[0], args[1], 0, true),
            else => null,
        };
        const io = c.ctx.io;
        const target = try c.resolveTarget(file);
        const lock = try c.fmtAlloc("{s}.lock", .{target});
        const fd = cwd().createFile(io, lock, .{ .exclusive = true }) catch |err| return c.fail(255, "error: could not lock config file {s}: {s}", .{ c.display(file), reason(err) });
        var published = false;
        defer if (!published) cwd().deleteFile(io, lock) catch {};
        defer fd.close(io);

        const stat = cwd().statFile(io, target, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return c.fail(3, "error: unable to read config file {s}: {s}", .{ file, reason(err) }),
        };
        const text = if (stat) |st| blk: {
            if (st.kind != .file) return c.fail(3, "error: invalid config file {s}", .{file});
            try fd.setPermissions(io, st.permissions);
            break :blk try cwd().readFileAlloc(io, target, c.a, .unlimited);
        } else "";
        const conf = try cfg.parsePrefix(c.a, text);
        if (conf.bad_line) |line| return c.badLine(.{ .file = c.display(file) }, line);
        const out = &c.result.writer;
        if (c.action == .rename or c.action == .remove) {
            var lines = std.mem.splitScalar(u8, text, '\n');
            var line: usize = 1;
            while (lines.next()) |raw| : (line += 1) {
                if (raw.len >= 512 * 1024) return c.fail(255, "error: refusing to work with overly long line in '{s}' on line {d}", .{ file, line });
            }
            editor.sectionEdit(out, text, &conf, args[0], if (c.action == .rename) args[1] else null) catch |err| switch (err) {
                error.NoSection => return c.fail(128, "fatal: no such section: {s}", .{args[0]}),
                error.InvalidSection => return c.fail(255, "error: invalid section name: {s}", .{args[1]}),
                else => return err,
            };
        } else {
            editor.change(c.a, out, text, &conf, .{
                .key = args[0],
                .value = value,
                .append = c.action == .add,
                .multiple = c.action == .unset_all or c.action == .replace,
            }, c.filter) catch |err| switch (err) {
                error.Missing => return 5,
                error.Multiple => {
                    try c.ctx.err.print("warning: {s} has multiple values\n", .{c.key});
                    if (c.action == .set and args.len == 2) try c.ctx.err.print("error: cannot overwrite multiple values with a single value\n       Use a regexp, --add or --replace-all to change {s}.\n", .{args[0]});
                    return 5;
                },
                else => return err,
            };
        }
        fd.writeStreamingAll(io, c.result.written()) catch |err| return c.fail(4, "error: failed to write new configuration file {s}: {s}", .{ lock, reason(err) });
        cwd().rename(lock, cwd(), target, io) catch |err| return c.fail(4, "error: could not write config file {s}: {s}", .{ file, reason(err) });
        published = true;
        return 0;
    }
};

fn originName(w: *std.Io.Writer, f: Str, nul: bool) !void {
    if (nul) return w.writeAll(f);
    for (f) |ch| {
        if (ch < 32 or ch >= 127 or ch == '"' or ch == '\\') break;
    } else return w.writeAll(f);
    try w.writeByte('"');
    for (f) |ch| switch (ch) {
        '"', '\\' => try w.writeAll(&.{ '\\', ch }),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        else => if (ch < 32 or ch >= 127) {
            try w.print("\\{o:0>3}", .{ch});
        } else try w.writeByte(ch),
    };
    try w.writeByte('"');
}

fn reason(err: anyerror) Str {
    return switch (err) {
        error.FileNotFound => "No such file or directory",
        error.PathAlreadyExists => "File exists",
        error.AccessDenied, error.PermissionDenied => "Permission denied",
        error.IsDir => "Is a directory",
        error.NotDir => "Not a directory",
        error.NoSpaceLeft => "No space left on device",
        else => "Input/output error",
    };
}

fn parseNumber(kind: Type, v: Str) !i64 {
    if (kind == .int) return cfg.integer(i64, v);
    return try cfg.integer(i32, v);
}
