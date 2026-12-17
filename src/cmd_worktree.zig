const std = @import("std");
const mem = std.mem;
const Dir = std.Io.Dir;
const Ctx = @import("main.zig").Ctx;
const ci = @import("cmd_index.zig");
const State = ci.State;
const index = @import("index.zig");
const ignore = @import("ignore.zig");
const Str = []const u8;
const Args = []const [:0]const u8;

fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return mem.startsWith(u8, a, b);
}

pub fn run(ctx: *Ctx, cmd: Str, args: Args) void {
    const code = execute(ctx, cmd, args) catch |err| switch (err) {
        error.Reported => ctx.exit(128),
        error.Usage => ctx.exit(129),
        error.Corrupt => ctx.die("index file corrupt", .{}),
        error.WriteIndex => ctx.die("Unable to write new index file", .{}),
        else => ctx.die("{s}: {t}", .{ cmd, err }),
    };
    ctx.exit(code);
}

const wt = @import("worktree.zig");
const object = @import("object.zig");

const Options = struct {
    paths: wt.Names = .empty,
    quiet: bool = false,
    verbose: bool = false,
    nul: bool = false,
    stdin: bool = false,
    nonmatching: bool = false,
    no_index: bool = false,
    dry: bool = false,
    force: bool = false,
    update: bool = false,
    renormalize: bool = false,
    all: bool = false,
    no_removal: bool = false,
    intent: bool = false,
    ignore_errors: bool = false,
    refresh: bool = false,
    ignore_missing: bool = false,
    chmod: ?bool = null,
    cached: bool = false,
    recursive: bool = false,
    ignore_unmatch: bool = false,
    warn_embedded: bool = true,

    fn parse(s: *State, cmd: Str, args: Args) !Options {
        var o: Options = .{ .ignore_errors = ci.enabled(s.cfg.get("add", "ignoreerrors") orelse s.cfg.get("add", "ignore-errors"), false) };
        var literal = false;
        const check = eq(cmd, "check-ignore");
        const adding = eq(cmd, "add");
        const removing = eq(cmd, "rm");
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (literal or arg.len < 2 or arg[0] != '-') {
                try o.paths.append(s.ctx.gpa, arg);
                continue;
            }
            if (eq(arg, "--")) {
                literal = true;
                continue;
            }
            if (starts(arg, "--")) {
                if (check and eq(arg, "--stdin")) {
                    o.stdin = true;
                } else if (check and eq(arg, "--non-matching")) {
                    o.nonmatching = true;
                } else if (check and eq(arg, "--no-index")) {
                    o.no_index = true;
                } else if (!adding and eq(arg, "--quiet")) {
                    o.quiet = true;
                } else if (!removing and eq(arg, "--verbose")) {
                    o.verbose = true;
                } else if (!check and eq(arg, "--dry-run")) {
                    o.dry = true;
                } else if (!check and eq(arg, "--force")) {
                    o.force = true;
                } else if (adding and eq(arg, "--no-warn-embedded-repo")) {
                    o.warn_embedded = false;
                } else if (adding and eq(arg, "--refresh")) {
                    o.refresh = true;
                } else if (adding and eq(arg, "--ignore-missing")) {
                    o.ignore_missing = true;
                } else if (adding and eq(arg, "--renormalize")) {
                    o.renormalize = true;
                } else if (adding and eq(arg, "--update")) {
                    o.update = true;
                } else if (adding and (eq(arg, "--all") or eq(arg, "--no-ignore-removal"))) {
                    o.all = true;
                    o.no_removal = false;
                } else if (adding and (eq(arg, "--no-all") or eq(arg, "--ignore-removal"))) {
                    o.all = false;
                    o.no_removal = true;
                } else if (adding and eq(arg, "--intent-to-add")) {
                    o.intent = true;
                } else if (adding and eq(arg, "--ignore-errors")) {
                    o.ignore_errors = true;
                } else if (adding and eq(arg, "--no-ignore-errors")) {
                    o.ignore_errors = false;
                } else if (adding and (eq(arg, "--chmod") or starts(arg, "--chmod="))) {
                    const mode = if (arg.len > 7) arg[8..] else blk: {
                        i += 1;
                        if (i == args.len) return s.usage(cmd);
                        break :blk args[i];
                    };
                    if (!eq(mode, "+x") and !eq(mode, "-x")) return s.fatal("--chmod param '{s}' must be either -x or +x", .{mode});
                    o.chmod = mode[0] == '+';
                } else if (removing and eq(arg, "--cached")) {
                    o.cached = true;
                } else if (removing and eq(arg, "--ignore-unmatch")) {
                    o.ignore_unmatch = true;
                } else return s.usage(cmd);
                continue;
            }
            for (arg[1..]) |c| switch (c) {
                'q' => if (!adding) {
                    o.quiet = true;
                } else return s.usage(cmd),
                'v' => if (!removing) {
                    o.verbose = true;
                } else return s.usage(cmd),
                'n' => if (check) {
                    o.nonmatching = true;
                } else {
                    o.dry = true;
                },
                'z' => if (check) {
                    o.nul = true;
                } else return s.usage(cmd),
                'r' => if (removing) {
                    o.recursive = true;
                } else return s.usage(cmd),
                'u' => if (adding) {
                    o.update = true;
                } else return s.usage(cmd),
                'A' => if (adding) {
                    o.all = true;
                    o.no_removal = false;
                } else return s.usage(cmd),
                'N' => if (adding) {
                    o.intent = true;
                } else return s.usage(cmd),
                'f' => if (!check) {
                    o.force = true;
                } else return s.usage(cmd),
                else => return s.usage(cmd),
            };
        }
        return o;
    }
};

fn execute(ctx: *Ctx, cmd: Str, args: Args) !u8 {
    var repo = ctx.openRepo();
    const a = ctx.gpa;
    const cwd = try std.process.currentPathAlloc(ctx.io, a);
    const cfg = try @import("cmd_config.zig").effective(ctx, @import("attr.zig").commonPath(&repo));
    const root = if (ctx.env.get("GIT_WORK_TREE")) |p| try std.fs.path.resolve(a, &.{ cwd, p }) else if (repo.common == null and ci.enabled(cfg.get("core", "bare"), false)) return bare(ctx) else if (repo.gitfile_root) |r| r else if (eq(std.fs.path.basename(repo.path), ".git")) std.fs.path.dirname(repo.path).? else cwd;
    if (ctx.env.get("GIT_WORK_TREE") == null and (eq(cwd, repo.path) or (starts(cwd, repo.path) and cwd[repo.path.len] == '/'))) return bare(ctx);
    const prefix = if (cwd.len > root.len and starts(cwd, root) and cwd[root.len] == '/') try mem.concat(a, u8, &.{ cwd[root.len + 1 ..], "/" }) else "";
    var s: State = .{ .ctx = ctx, .repo = &repo, .cfg = cfg, .root = root, .prefix = prefix };
    const status = if (eq(cmd, "status")) try @import("status.zig").Options.parse(&s, args) else null;
    const o = if (status) |opts| Options{ .paths = opts.paths } else try Options.parse(&s, cmd, args);
    const file = if (ctx.env.get("GIT_INDEX_FILE")) |p| try std.fs.path.resolve(a, &.{ cwd, p }) else try std.fs.path.join(a, &.{ repo.path, "index" });
    const check = eq(cmd, "check-ignore");
    var lock: ?index.Lock = null;
    defer if (lock) |*l| l.deinit(ctx.io);
    if (!check and (status == null or ci.enabled(ctx.env.get("GIT_OPTIONAL_LOCKS"), true))) {
        const lock_path = try mem.concat(a, u8, &.{ file, ".lock" });
        lock = index.Lock.acquire(ctx.io, lock_path, file) catch |err| if (status != null) null else switch (err) {
            error.PathAlreadyExists => return ci.lockFailed(&s, lock_path),
            else => return s.fatal("Unable to create '{s}': {t}", .{ lock_path, err }),
        };
    }
    const stamp = if (Dir.cwd().statFile(ctx.io, file, .{})) |st| st.mtime.nanoseconds else |_| 0;
    if (!o.no_index) {
        const raw = Dir.cwd().readFileAlloc(ctx.io, file, a, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (raw) |data| s.idx = index.Index.decode(a, repo.algo, data, ctx.err) catch |err| switch (err) {
            error.ShortIndex => return s.fatal("{s}: index file smaller than expected", .{ctx.env.get("GIT_INDEX_FILE") orelse ".git/index"}),
            else => return err,
        };
    }
    if (check) return checkIgnore(&s, o);
    const paths = try a.alloc(Str, o.paths.items.len);
    for (o.paths.items, paths) |arg, *p| {
        const removing = eq(cmd, "rm");
        const path = try normalize(&s, arg, removing);
        p.* = mem.trimEnd(u8, path, "/");
        if (removing and path.len != p.len and !try wt.trackedBelow(&s, p.*)) p.* = path;
    }
    if (eq(cmd, "rm") and paths.len == 1) {
        if (s.idx.find(mem.trimEnd(u8, paths[0], "/"))) |entry| {
            if (entry.stat.mode == 0o160000 and entry.flags & index.skip == 0) {
                try @import("sub_files.zig").remove(&s, &lock.?, entry.*, o.force, o.dry, o.quiet, o.cached);
                return s.code;
            }
        }
    }
    if (status) |opts| try opts.run(&s, paths, stamp) else if (eq(cmd, "rm")) try remove(&s, o, paths, stamp) else try add(&s, o, paths, stamp);
    if (s.dirty and !o.dry and lock != null) {
        // Moving the index timestamp forward must not make an unchecked
        // stat hit trustworthy on the next invocation.
        for (s.idx.entries.items) |*e| {
            if (e.stage != 0 or e.flags != 0 or e.stat.size == 0 or !wt.racy(e.stat, stamp)) continue;
            if (status != null and wt.selected(paths, e.path)) continue;
            const st = (wt.stat(&s, e) catch continue) orelse continue;
            if (st.size == e.stat.size and st.mode == e.stat.mode and (s.changed(e.*, st) catch true)) e.stat.size = 0;
        }
        if (s.idx.version == 0) s.idx.version = try s.initialVersion();
        const bytes = try s.idx.encode(a, repo.algo);
        lock.?.commit(ctx.io, bytes) catch if (status == null) {
            return error.WriteIndex;
        };
    }
    return s.code;
}

fn bare(ctx: *Ctx) error{Reported} {
    ctx.err.writeAll("fatal: this operation must be run in a work tree\n") catch {};
    return error.Reported;
}

fn normalize(s: *State, arg: Str, removing: bool) !Str {
    if (arg.len == 0) return s.fatal("empty string is not a valid pathspec. please use . instead if you meant to match all paths", .{});
    var raw = arg;
    var prefix = s.prefix;
    if (!ci.enabled(s.ctx.env.get("GIT_LITERAL_PATHSPECS"), false) and starts(arg, ":")) {
        if (starts(arg, ":/") or starts(arg, ":(top)")) {
            prefix = "";
            raw = if (starts(arg, ":/")) arg[2..] else arg[6..];
        } else if (starts(arg, ":(literal)")) {
            raw = arg[10..];
        } else if (removing and (starts(arg, ":!") or starts(arg, ":^") or starts(arg, ":("))) {
            // Never interpret exclusion or unknown pathspec magic as a
            // positive match on a similarly named tracked file.
            return s.fatal("unsupported pathspec '{s}'", .{arg});
        } else raw = arg[1..];
    }
    const resolved = try std.fs.path.resolve(s.ctx.gpa, &.{ s.root, prefix, raw });
    if (eq(resolved, s.root)) return "";
    if (!starts(resolved, s.root) or resolved[s.root.len] != '/')
        return s.fatal("{s}: '{s}' is outside repository at '{s}'", .{ arg, arg, s.root });
    var path: Str = resolved[s.root.len + 1 ..];
    if (mem.endsWith(u8, raw, "/")) path = try mem.concat(s.ctx.gpa, u8, &.{ path, "/" });
    if (removing) return path;
    for (path, 0..) |c, i| {
        if (c != '/') continue;
        const parent = path[0..i];
        if (s.idx.find(parent)) |e| {
            if (e.stat.mode == 0o160000 and i + 1 < path.len) return s.fatal("Pathspec '{s}' is in submodule '{s}'", .{ arg, parent });
        }
        const st = Dir.cwd().statFile(s.ctx.io, try s.workPath(parent), .{ .follow_symlinks = false }) catch break;
        if (st.kind == .sym_link) return s.fatal("pathspec '{s}' is beyond a symbolic link", .{arg});
    }
    return path;
}

fn checkIgnore(s: *State, o: Options) !u8 {
    const args = o.paths.items;
    if (o.stdin and args.len != 0) return s.fatal("cannot specify pathnames with --stdin", .{});
    if (!o.stdin and o.nul) return s.fatal("-z only makes sense with --stdin", .{});
    if (!o.stdin and args.len == 0) return s.fatal("no path specified", .{});
    if (o.quiet and args.len > 1) return s.fatal("--quiet is only valid with a single pathname", .{});
    if (o.quiet and o.verbose) return s.fatal("cannot have both --quiet and --verbose", .{});
    if (o.nonmatching and !o.verbose) return s.fatal("--non-matching is only valid with --verbose", .{});
    var m = try ignore.Matcher.init(s);
    var found = false;
    if (o.stdin) {
        var buf: [65536]u8 = undefined;
        var input = std.Io.File.stdin().readerStreaming(s.ctx.io, &buf);
        while (try input.interface.takeDelimiter(if (o.nul) 0 else '\n')) |line| {
            const path = if (o.nul) line else ci.unquote(s.ctx.gpa, line) catch return s.fatal("line is badly quoted", .{});
            found = try checkOne(s, o, &m, path) or found;
            try s.ctx.out.flush();
        }
    } else {
        for (args) |arg| _ = try normalize(s, arg, false);
        for (args) |arg| found = try checkOne(s, o, &m, arg) or found;
    }
    return @intFromBool(!found);
}

fn checkOne(s: *State, o: Options, m: *ignore.Matcher, arg: Str) !bool {
    if (starts(arg, ":!") or starts(arg, ":^") or starts(arg, ":(exclude)"))
        return s.fatal("{s}: pathspec magic not supported by this command: 'exclude' (mnemonic: '!')", .{arg});
    if (starts(arg, ":(") and !starts(arg, ":(top)")) {
        const end = mem.indexOfAny(u8, arg[2..], ":,)") orelse arg.len - 2;
        return s.fatal("{s}: pathspec magic not supported by this command: '{s}'", .{ arg, arg[2..][0..end] });
    }
    const normalized = try normalize(s, arg, false);
    const path = mem.trimEnd(u8, normalized, "/");
    var rule: ?ignore.Rule = null;
    if (path.len != 0 and s.idx.find(path) == null and !try wt.trackedBelow(s, path)) {
        const st = s.stat(path, null) catch null;
        rule = try m.match(path, normalized.len != path.len or (st != null and st.?.mode == 0o040000));
    }
    const found = rule != null and (o.verbose or !rule.?.negative);
    if (!o.quiet and (found or o.nonmatching)) {
        const w = s.ctx.out;
        const high = ci.enabled(s.cfg.get("core", "quotepath"), true);
        if (o.verbose) {
            if (rule) |r| {
                if (o.nul) try w.writeAll(r.source) else try ci.quoted(w, r.source, high);
                try w.print("{c}{d}{c}{s}{c}", .{ @as(u8, if (o.nul) 0 else ':'), r.number, @as(u8, if (o.nul) 0 else ':'), r.raw, @as(u8, if (o.nul) 0 else '\t') });
            } else try w.writeAll(if (o.nul) "\x00\x00\x00" else "::\t");
        }
        if (o.nul) try w.writeAll(arg) else try ci.quoted(w, arg, high);
        try w.writeByte(if (o.nul) 0 else '\n');
    }
    return found;
}

fn unmatched(s: *State, arg: Str) error{Reported} {
    return s.fatal("pathspec '{s}' did not match any files", .{arg});
}

fn add(s: *State, o: Options, paths: []const Str, stamp: i96) !void {
    const a = s.ctx.gpa;
    const err = s.ctx.err;
    if (o.ignore_missing and !o.dry) return s.fatal("the option '--ignore-missing' requires '--dry-run'", .{});
    if (o.update and o.all) return s.fatal("options '-A' and '-u' cannot be used together", .{});
    if (paths.len == 0 and !o.update and !o.all) {
        try err.writeAll("Nothing specified, nothing added.\n");
        if (ci.enabled(s.cfg.get("advice", "addemptypathspec"), true))
            try err.writeAll("hint: Maybe you wanted to say 'git add .'?\nhint: Turn this message off by running\nhint: \"git config advice.addEmptyPathspec false\"\n");
        return;
    }
    if (o.refresh) {
        for (paths, o.paths.items) |path, arg| {
            if (s.idx.find(path) == null and !try wt.trackedBelow(s, path)) return unmatched(s, arg);
        }
        for (s.idx.entries.items) |*e| {
            if (e.stage != 0 or e.flags != 0 or e.stat.mode == 0o160000 or !wt.selected(paths, e.path)) continue;
            const st = try wt.stat(s, e) orelse continue;
            if (!try wt.modified(s, e.*, st, stamp) and !std.meta.eql(st, e.stat)) {
                e.stat = st;
                s.dirty = true;
            }
        }
        return;
    }
    var scan: wt.Scan = .{ .matcher = try ignore.Matcher.init(s), .paths = paths, .all = true, .adding = true, .force = o.force };
    var refused: wt.Names = .empty;
    for (paths, o.paths.items) |path, arg| {
        if (path.len == 0 or try wt.trackedBelow(s, path)) continue;
        const old = s.idx.find(path);
        const st = s.stat(path, old) catch |e| switch (e) {
            error.UnsupportedFile => continue,
            else => return e,
        };
        if (mem.endsWith(u8, arg, "/") and (st == null or st.?.mode != 0o040000)) return unmatched(s, arg);
        if (old != null) continue;
        if (st == null and !o.ignore_missing) return unmatched(s, arg);
        if (o.update or o.renormalize or o.force) continue;
        for (0..path.len + 1) |i| {
            if (i != path.len and path[i] != '/') continue;
            const part = path[0..i];
            if (try scan.matcher.one(part, i != path.len or (st != null and st.?.mode == 0o040000))) |r| {
                if (!r.negative) {
                    try refused.append(a, part);
                    break;
                }
            }
        }
    }
    if (!o.update and !o.renormalize) try scan.run();
    // Stage tracked edits and deletions before newly discovered files.
    const snapshot = try a.dupe(index.Entry, s.idx.entries.items);
    for (snapshot, 0..) |entry, i| {
        if (i != 0 and eq(snapshot[i - 1].path, entry.path)) continue;
        if (!wt.selected(paths, entry.path) or entry.flags & (index.skip | index.assume) != 0) continue;
        // Stage 2 carries our mode for a conflicted path.
        var e = if (entry.stage == 1 and i + 1 < snapshot.len and snapshot[i + 1].stage == 2 and eq(snapshot[i + 1].path, entry.path)) snapshot[i + 1] else entry;
        if (try wt.stat(s, &e)) |st| {
            if (entry.stat.mode == 0o160000 and st.mode == 0o040000) {
                const id = try @import("scale_gitlink.zig").head(s, e.path) orelse continue;
                if (!id.eql(e.oid) and !o.intent) {
                    e.oid = id;
                    e.stat = st;
                    e.stat.mode = 0o160000;
                    if (o.verbose or o.dry) try s.ctx.out.print("add '{s}'\n", .{e.path});
                    if (!try ci.install(s, .{ .add = true, .replace = true }, e)) return addFailure(s, o, e.path);
                }
                continue;
            }
            if (o.intent) {
                if ((o.dry or o.verbose) and entry.flags & index.intent == 0 and try wt.modified(s, e, st, stamp)) try s.ctx.out.print("add '{s}'\n", .{entry.path});
                continue;
            }
            try stage(s, o, entry.path, st, entry, stamp);
        } else if (!o.no_removal and !o.renormalize) {
            if (o.dry or o.verbose) try s.ctx.out.print("remove '{s}'\n", .{entry.path});
            s.dirty = s.idx.remove(entry.path) or s.dirty;
        }
    }
    if (refused.items.len != 0) {
        try err.writeAll("The following paths are ignored by one of your .gitignore files:\n");
        mem.sort(Str, refused.items, {}, wt.less);
        for (refused.items, 0..) |name, i| {
            if (i == 0 or !eq(name, refused.items[i - 1])) try err.print("{s}\n", .{name});
        }
        if (ci.enabled(s.cfg.get("advice", "addignoredfile"), true))
            try err.writeAll("hint: Use -f if you really want to add them.\nhint: Turn this message off by running\nhint: \"git config advice.addIgnoredFile false\"\n");
        s.code = 1;
    }
    for (scan.files.items) |path| {
        const st = try s.stat(path, null) orelse continue;
        if (st.mode != 0o040000) try stage(s, o, path, st, null, stamp) else try @import("sub_store.zig").embedded(s, path, o.warn_embedded, o.dry, o.verbose);
    }
    if (o.chmod) |plus| {
        for (s.idx.entries.items) |*e| {
            if (!wt.selected(paths, e.path)) continue;
            if (e.stat.mode & 0o170000 != 0o100000) {
                try err.print("error: cannot chmod {s}x '{s}'\n", .{ if (plus) "+" else "-", e.path });
                s.code = 255;
                continue;
            }
            e.stat.mode = if (plus) 0o100755 else 0o100644;
            s.idx.invalidate(e.path);
            s.dirty = true;
        }
    }
}

fn stage(s: *State, o: Options, path: Str, st: index.Stat, old: ?index.Entry, stamp: i96) !void {
    const intent = o.intent and old == null;
    if (old) |e| {
        if (!o.renormalize and e.stage == 0 and std.meta.eql(st, e.stat) and
            !wt.racy(st, stamp) and e.flags & index.intent == 0) return;
    }
    const raw: Str = if (intent) "" else s.content(path, st.mode) catch |e| {
        try s.ctx.err.print("error: open(\"{s}\"): {s}\n", .{ path, if (e == error.AccessDenied) "Permission denied" else if (e == error.IsDir) "Is a directory" else @errorName(e) });
        return addFailure(s, o, path);
    };
    const data = if (intent or o.dry) raw else try @import("convert.zig").clean(s, path, st.mode, raw, if (o.renormalize) .renormalize else .write);
    const oid = if (o.dry) object.hash(s.repo.algo, .blob, data) else s.repo.writeObject(.blob, data) catch return addFailure(s, o, path);
    const e: index.Entry = .{ .path = path, .oid = oid, .stat = if (intent) .{ .mode = st.mode } else st, .flags = if (intent) index.intent else 0 };
    if ((o.verbose or o.dry) and (old == null or old.?.stage != 0 or !wt.same(old.?, e))) try s.ctx.out.print("add '{s}'\n", .{path});
    if (!try ci.install(s, .{ .add = true, .replace = true }, e)) return addFailure(s, o, path);
}

fn addFailure(s: *State, o: Options, path: Str) !void {
    try s.ctx.err.print("error: unable to index file '{s}'\n", .{path});
    if (!o.ignore_errors) return s.fatal("adding files failed", .{});
    s.code = 1;
}

fn remove(s: *State, o: Options, paths: []const Str, stamp: i96) !void {
    if (paths.len == 0) return s.fatal("No pathspec was given. Which files should I remove?", .{});
    for (paths, o.paths.items) |path, arg| {
        if (try wt.trackedBelow(s, path)) {
            if (!o.recursive) return s.fatal("not removing '{s}' recursively without -r", .{arg});
        } else if (!o.ignore_unmatch and (s.idx.find(path) == null or mem.endsWith(u8, arg, "/"))) return unmatched(s, arg);
    }
    var head = if (o.force) null else try wt.Head.read(s);
    var files: wt.Names = .empty;
    var problems = [_]wt.Names{ .empty, .empty, .empty };
    const a = s.ctx.gpa;
    for (s.idx.entries.items) |*e| {
        if (!wt.selected(paths, e.path)) continue;
        if (e.flags & index.skip != 0 or e.stat.mode == 0o160000) return s.fatal("unsupported sparse or submodule entry '{s}'", .{e.path});
        if (files.items.len != 0 and eq(files.items[files.items.len - 1], e.path)) continue;
        try files.append(a, e.path);
        if (o.force or e.stage != 0) continue;
        const local = if (try wt.stat(s, e)) |st| try wt.modified(s, e.*, st, stamp) else blk: {
            // A replaced parent can hide a tracked file. Only probe for
            // existence here, never read or unlink through the link.
            const actual = Dir.cwd().statFile(s.ctx.io, try s.workPath(e.path), .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => return err,
            };
            if (actual.kind == .directory) continue;
            break :blk true;
        };
        const staged = if (head.?.tree.find(e.path)) |old| !wt.same(old.*, e.*) else true;
        if (local and staged) {
            if (!o.cached or e.flags & index.intent == 0) try problems[0].append(a, e.path);
        } else if (!o.cached and (staged or local)) try problems[if (staged) @as(usize, 1) else 2].append(a, e.path);
    }
    const reasons = [_]Str{ "staged content different from both the\nfile and the HEAD", "changes staged in the index", "local modifications" };
    for (problems, 0..) |list, i| {
        if (list.items.len == 0) continue;
        const err = s.ctx.err;
        try err.print("error: the following {s} {s}:\n", .{ if (list.items.len == 1) "file has" else "files have", reasons[i] });
        for (list.items) |path| try err.print("    {s}\n", .{path});
        if (ci.enabled(s.cfg.get("advice", "rmhints"), true)) try err.writeAll(if (i == 0) "(use -f to force removal)\n" else "(use --cached to keep the file, or -f to force removal)\n");
        s.code = 1;
    }
    if (s.code != 0 or files.items.len == 0) return;
    var root = try Dir.cwd().openDir(s.ctx.io, s.root, .{});
    defer root.close(s.ctx.io);
    for (files.items) |path| {
        if (!o.quiet) try s.ctx.out.print("rm '{s}'\n", .{path});
        if (o.dry) continue;
        if (!o.cached) unlink(s, root, path, 0) catch |e| return s.fatal("git rm: '{s}': {s}", .{ path, if (e == error.AccessDenied) "Permission denied" else if (e == error.IsDir) "Is a directory" else @errorName(e) });
        s.dirty = s.idx.remove(path) or s.dirty;
    }
}

// Walk relative to open directory descriptors. A replaced parent symlink
// must never redirect removal to a target outside the worktree.
fn unlink(s: *State, dir: Dir, path: Str, depth: usize) anyerror!void {
    if (depth > 1024) return error.TooDeep;
    const io = s.ctx.io;
    if (mem.indexOfScalar(u8, path, '/')) |slash| {
        const name = path[0..slash];
        var sub = dir.openDir(io, name, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => return,
            else => return e,
        };
        defer sub.close(io);
        try unlink(s, sub, path[slash + 1 ..], depth + 1);
        dir.deleteDir(io, name) catch {};
    } else {
        dir.deleteFile(io, path) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
    }
}
