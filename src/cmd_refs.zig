const std = @import("std");
const main = @import("main.zig");
const Ctx = main.Ctx;
const refs = @import("refs.zig");
const index = @import("index.zig");
const mem = std.mem;
const Str = []const u8;
const Args = []const [:0]const u8;

fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return mem.startsWith(u8, a, b);
}

/// `:path` and `:N:path` name the blob staged in the index (stage 0 by default).
/// `:/text` searches commit messages and is not handled here.
pub fn indexRevision(ctx: *Ctx, r: *const @import("repo.zig").Repo, name: Str, other: *?u2) !?@import("object.zig").Oid {
    if (name.len < 2 or name[0] != ':' or name[1] == '/') return null;
    var path = name[1..];
    var stage: u2 = 0;
    if (path.len >= 2 and path[1] == ':' and path[0] >= '0' and path[0] <= '3') {
        stage = @intCast(path[0] - '0');
        path = path[2..];
    }
    const cwd = try std.process.currentPathAlloc(ctx.io, ctx.gpa);
    const file = if (ctx.env.get("GIT_INDEX_FILE")) |p| try std.fs.path.resolve(ctx.gpa, &.{ cwd, p }) else try std.fs.path.join(ctx.gpa, &.{ r.path, "index" });
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, file, ctx.gpa, .unlimited) catch return error.NotFound;
    var discard: std.Io.Writer.Discarding = .init(&.{});
    const idx = index.Index.decode(ctx.gpa, r.algo, data, &discard.writer) catch return error.NotFound;
    var i = idx.lower(path);
    while (i < idx.entries.items.len and eq(idx.entries.items[i].path, path)) : (i += 1) {
        if (idx.entries.items[i].stage == stage) return idx.entries.items[i].oid;
        if (other.* == null) other.* = idx.entries.items[i].stage;
    }
    return error.NotFound;
}

/// Git's diagnosis for an index path that did not resolve (setup.c/object-name.c).
fn indexMissing(ctx: *Ctx, name: Str, other: ?u2) noreturn {
    const has_stage = name.len >= 3 and name[2] == ':' and name[1] >= '0' and name[1] <= '3';
    const path = if (has_stage) name[3..] else name[1..];
    if (other) |found| ctx.die("path '{s}' is in the index, but not at stage {c}\nhint: Did you mean ':{d}:{s}'?", .{ path, if (has_stage) name[1] else '0', found, path });
    std.Io.Dir.cwd().access(ctx.io, path, .{}) catch ctx.die("path '{s}' does not exist (neither on disk nor in the index)", .{path});
    ctx.die("path '{s}' exists on disk, but not in the index", .{path});
}

pub fn check(ctx: *Ctx, args: Args) !void {
    const usage = "git check-ref-format [--normalize] [<options>] <refname>\n   or: git check-ref-format --branch <branchname-shorthand>";
    if (args.len == 2 and eq(args[0], "--branch")) {
        var name: Str = args[1];
        if (starts(name, "@{-")) {
            const repo = @import("repo.zig");
            var failure: repo.OpenFailure = .{};
            if (repo.open(ctx.io, ctx.gpa, ctx.env, &failure)) |opened| {
                var r = opened;
                defer r.deinit();
                const root = std.fs.path.dirname(r.path) orelse r.path;
                const cwd = try std.process.currentPathAlloc(ctx.io, ctx.gpa);
                var limits = mem.tokenizeScalar(u8, ctx.env.get("GIT_CEILING_DIRECTORIES") orelse "", ':');
                while (limits.next()) |limit| {
                    if (ctx.env.get("GIT_DIR") == null and starts(cwd, limit) and cwd.len > limit.len and cwd[limit.len] == '/' and limit.len >= root.len) break;
                } else name = refs.previousBranch(&r, name) catch name;
            } else |_| {}
        }
        const full = try std.fmt.allocPrint(ctx.gpa, "refs/heads/{s}", .{name});
        if (eq(name, "HEAD") or starts(name, "-") or !refs.valid(full, false, false)) ctx.die("'{s}' is not a valid branch name", .{name});
        return ctx.out.print("{s}\n", .{name});
    }
    var one = false;
    var pattern = false;
    var normalize = false;
    var i: usize = 0;
    while (i < args.len and starts(args[i], "-")) : (i += 1) {
        const a = args[i];
        if (eq(a, "--allow-onelevel")) one = true else if (eq(a, "--no-allow-onelevel")) one = false else if (eq(a, "--refspec-pattern")) pattern = true else if (eq(a, "--normalize") or eq(a, "--print")) normalize = true else ctx.usage(usage);
    }
    if (i + 1 != args.len) ctx.usage(usage);
    var name: Str = args[i];
    if (normalize) {
        var buf: std.ArrayList(u8) = .empty;
        for (name) |c| {
            if (c == '/' and (buf.items.len == 0 or buf.items[buf.items.len - 1] == '/')) continue;
            try buf.append(ctx.gpa, c);
        }
        name = buf.items;
    }
    if (!refs.valid(name, one, pattern)) ctx.exit(1);
    if (normalize) try ctx.out.print("{s}\n", .{name});
}

const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;
const commit = @import("commit.zig");
const Config = @import("config.zig").Config;

fn ident(ctx: *Ctx, cfg: *const Config) !commit.Ident {
    const name = ctx.env.get("GIT_COMMITTER_NAME") orelse cfg.get("user", "name") orelse ctx.env.get("USER") orelse "unknown";
    const email = ctx.env.get("GIT_COMMITTER_EMAIL") orelse cfg.get("user", "email") orelse ctx.env.get("EMAIL") orelse "";
    const date = if (ctx.env.get("GIT_COMMITTER_DATE")) |d| blk: {
        const buf = try ctx.gpa.alloc(u8, 64);
        break :blk commit.parseRawDate(d, buf) catch {
            const secs = @import("refs_date.zig").parse(d) catch ctx.die("invalid date format: {s}", .{d});
            break :blk try std.fmt.bufPrint(buf, "{d} +0000", .{secs});
        };
    } else try std.fmt.allocPrint(ctx.gpa, "{d} +0000", .{@divFloor(std.Io.Clock.now(.real, ctx.io).nanoseconds, std.time.ns_per_s)});
    return .{ .name = commit.trimCrud(name), .email = commit.trimCrud(email), .date = date };
}

pub fn transaction(ctx: *Ctx, r: *const Repo, msg: Str, force: bool) !refs.Transaction {
    const cfg = try ctx.gpa.create(Config);
    cfg.* = try refs.readConfig(r);
    if (cfg.get("core", "logAllRefUpdates")) |mode| {
        const values = [_]Str{ "always", "true", "yes", "on", "false", "no", "off", "" };
        for (values) |v| {
            if (std.ascii.eqlIgnoreCase(v, mode)) break;
        } else _ = std.fmt.parseInt(i32, mode, 10) catch ctx.die("bad boolean config value '{s}' for 'core.logallrefupdates'", .{mode});
    }
    return .{ .hook = .{ .ctx = ctx }, .store = .{ .repo = r }, .cfg = cfg, .ident = try ident(ctx, cfg), .msg = msg, .force_log = force };
}

fn apply(tx: *refs.Transaction, updates: []const refs.Update) !void {
    defer tx.deinit();
    try tx.prepare(updates);
    try tx.commit();
}

fn report(ctx: *Ctx, detail: Str) noreturn {
    ctx.err.print("error: {s}\n", .{detail}) catch {};
    ctx.exit(1);
}

fn oidArg(ctx: *Ctx, r: *const Repo, arg: Str, old: bool) Oid {
    if (old and arg.len == 0) return .{ .algo = r.algo };
    return refs.resolve(r, arg, ctx.err) catch ctx.die("{s}: not a valid {s}SHA1", .{ arg, if (old) "old " else "" });
}

pub fn update(ctx: *Ctx, args: Args) !void {
    const usage = "git update-ref [<options>] [-d] <refname> [<new-val>] [<old-val>]";
    var r = ctx.openRepo();
    defer r.deinit();
    var deleting = false;
    var force = false;
    var direct = false;
    var stdin = false;
    var nul = false;
    var msg: Str = "";
    var positional: std.ArrayList(Str) = .empty;
    var options = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!options or !starts(a, "-")) {
            try positional.append(ctx.gpa, a);
        } else if (eq(a, "--")) {
            options = false;
        } else if (eq(a, "--stdin")) {
            stdin = true;
        } else if (eq(a, "-z")) {
            nul = true;
        } else if (eq(a, "-d")) {
            deleting = true;
        } else if (eq(a, "--no-deref") or eq(a, "--deref")) {
            direct = eq(a, "--no-deref");
        } else if (eq(a, "--create-reflog") or eq(a, "--no-create-reflog")) {
            force = eq(a, "--create-reflog");
        } else if (starts(a, "-m")) {
            if (a.len == 2) i += 1;
            if (i >= args.len) ctx.usage(usage);
            msg = if (a.len == 2) args[i] else a[2..];
            if (msg.len == 0) ctx.die("Refusing to perform update with empty message.", .{});
        } else ctx.usage(usage);
    }
    const p = positional.items;
    if (stdin) {
        if (p.len != 0 or deleting) ctx.usage(usage);
        var batch = try transaction(ctx, &r, msg, force);
        @import("refs_stdin.zig").run(ctx, &batch, nul, direct) catch |e| ctx.die("{s}", .{if (batch.detail.len == 0) @errorName(e) else batch.detail});
        return;
    }
    if (nul) ctx.usage(usage);
    const min: usize = if (deleting) 1 else 2;
    if (p.len < min or p.len > min + 1) ctx.usage(usage);
    const zero: Oid = .{ .algo = r.algo };
    const new = if (deleting) zero else oidArg(ctx, &r, p[1], false);
    var old = if (p.len > min) oidArg(ctx, &r, p[min], true) else null;
    if (deleting and old != null and old.?.eql(zero)) old = null;
    var tx = try transaction(ctx, &r, msg, force);
    apply(&tx, &.{.{ .name = p[0], .new = new, .old = old, .no_deref = direct }}) catch |e| {
        const detail = if (tx.detail.len != 0) tx.detail else @errorName(e);
        if (deleting) report(ctx, detail);
        ctx.die("update_ref failed for ref '{s}': {s}", .{ p[0], detail });
    };
}

pub fn symbolic(ctx: *Ctx, args: Args) !void {
    const usage = "git symbolic-ref [-q] [--short] [--no-recurse] <name> [<ref>]";
    var r = ctx.openRepo();
    defer r.deinit();
    var s: refs.Store = .{ .repo = &r };
    var quiet = false;
    var short = false;
    var deleting = false;
    var recurse = true;
    var msg: Str = "";
    var p: std.ArrayList(Str) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--short")) short = true else if (eq(a, "-d") or eq(a, "--delete")) deleting = true else if (eq(a, "--quiet") or eq(a, "-q")) quiet = true else if (eq(a, "--no-recurse") or eq(a, "--recurse")) recurse = eq(a, "--recurse") else if (eq(a, "-m")) {
            i += 1;
            if (i == args.len) ctx.usage(usage);
            msg = args[i];
            if (msg.len == 0) ctx.die("Refusing to perform update with empty message", .{});
        } else if (starts(a, "-")) ctx.usage(usage) else try p.append(ctx.gpa, a);
    }
    if (p.items.len < 1 or p.items.len > 2 or (deleting and p.items.len != 1)) ctx.usage(usage);
    const name = p.items[0];
    if (p.items.len == 1 and !deleting) {
        const value = s.raw(name) catch |e| switch (e) {
            error.IsDir => refs.Value{},
            else => ctx.die("No such ref: {s}", .{name}),
        };
        const immediate = value.target orelse {
            if (quiet) ctx.exit(1);
            ctx.die("ref {s} is not a symbolic ref", .{name});
        };
        const dest = if (recurse) (s.follow(name) catch ctx.die("No such ref: {s}", .{name})).name else immediate;
        return ctx.out.print("{s}\n", .{if (short) s.shorten(dest) else dest});
    }
    var u: refs.Update = .{ .name = name, .no_deref = true };
    if (deleting) {
        if (eq(name, "HEAD") and (s.raw(name) catch refs.Value{}).target == null) ctx.die("Cannot delete HEAD, not a symbolic ref", .{});
        if (eq(name, "HEAD")) ctx.die("deleting 'HEAD' is not allowed", .{});
        u.symbolic_only = true;
        u.new = .{ .algo = r.algo };
    } else {
        const target = p.items[1];
        if (eq(name, "HEAD") and !starts(target, "refs/")) ctx.die("Refusing to point HEAD outside of refs/", .{});
        if (!refs.valid(target, true, false)) ctx.die("Refusing to set '{s}' to invalid ref '{s}'", .{ name, target });
        u.target = target;
    }
    var tx = try transaction(ctx, &r, msg, false);
    apply(&tx, &.{u}) catch |e| {
        if (starts(tx.detail, "Cannot delete")) ctx.die("{s}", .{tx.detail});
        report(ctx, if (tx.detail.len == 0) @errorName(e) else tx.detail);
    };
    if (tx.detail.len != 0) try ctx.err.print("error: {s}\n", .{tx.detail});
}

const Show = struct {
    heads: bool = false,
    tags: bool = false,
    hash: bool = false,
    deref: bool = false,
    quiet: bool = false,
    length: usize = 64,

    fn matches(opts: Show, name: Str, patterns: []const Str) bool {
        if (opts.heads or opts.tags) {
            if (!(opts.heads and starts(name, "refs/heads/")) and !(opts.tags and starts(name, "refs/tags/"))) return false;
        }
        for (patterns) |p| {
            if (mem.endsWith(u8, name, p) and (name.len == p.len or name[name.len - p.len - 1] == '/')) return true;
        }
        return patterns.len == 0;
    }

    fn print(opts: Show, ctx: *Ctx, r: *const Repo, ref: refs.Ref) !void {
        const oid = ref.value.oid.?;
        var buf: [64]u8 = undefined;
        if (!r.hasObject(&oid)) ctx.die("git show-ref: bad ref {s} ({s})", .{ ref.name, oid.hex(&buf) });
        if (opts.quiet) return;
        const hex = refs.abbrev(r, oid, opts.length, &buf);
        if (opts.hash) try ctx.out.print("{s}\n", .{hex}) else try ctx.out.print("{s} {s}\n", .{ hex, ref.name });
        if (opts.deref) {
            const target = ref.value.peeled orelse (refs.peel(r, oid, null) catch return);
            if (!target.eql(oid)) try ctx.out.print("{s} {s}^{{}}\n", .{ refs.abbrev(r, target, opts.length, &buf), ref.name });
        }
    }
};

pub fn show(ctx: *Ctx, args: Args) !void {
    if (args.len == 1 and eq(mem.sliceTo(args[0], '='), "--exclude-existing")) return @import("plumbing_rev.zig").exclude(ctx, args[0]);
    var r = ctx.openRepo();
    defer r.deinit();
    var s: refs.Store = .{ .repo = &r };
    var opts: Show = .{};
    var mode: enum { list, verify, exists, exclude } = .list;
    var head = false;
    var options = true;
    var names: std.ArrayList(Str) = .empty;
    for (args) |a| {
        if (!options or !starts(a, "-")) {
            try names.append(ctx.gpa, a);
        } else if (eq(a, "--")) {
            options = false;
        } else if (eq(a, "--verify") or eq(a, "--exists") or eq(a, "--exclude-existing")) {
            if (mode != .list) ctx.die("only one of '--exclude-existing', '--verify' or '--exists' can be given", .{});
            mode = if (eq(a, "--verify")) .verify else if (eq(a, "--exists")) .exists else .exclude;
        } else if (eq(a, "--head")) {
            head = true;
        } else if (eq(a, "--heads")) {
            opts.heads = true;
        } else if (eq(a, "--tags")) {
            opts.tags = true;
        } else if (eq(a, "--dereference")) {
            opts.deref = true;
        } else if (eq(a, "--quiet")) {
            opts.quiet = true;
        } else if (eq(a, "--hash") or starts(a, "--hash=") or eq(a, "--abbrev") or starts(a, "--abbrev=")) {
            if (starts(a, "--hash")) opts.hash = true;
            if (mem.indexOfScalar(u8, a, '=')) |i| {
                opts.length = std.fmt.parseInt(usize, a[i + 1 ..], 10) catch ctx.usage("git show-ref");
            } else if (eq(a, "--abbrev")) opts.length = 7;
        } else {
            for (a[1..], 1..) |c, i| switch (c) {
                'q' => opts.quiet = true,
                'd' => opts.deref = true,
                's' => {
                    opts.hash = true;
                    if (i + 1 < a.len) opts.length = std.fmt.parseInt(usize, a[i + 1 ..], 10) catch ctx.usage("git show-ref");
                    break;
                },
                else => ctx.usage("git show-ref"),
            };
        }
    }
    const p = names.items;
    switch (mode) {
        .exclude => ctx.usage("git show-ref"),
        .exists => {
            if (p.len == 0) ctx.die("--exists requires a reference", .{});
            if (p.len != 1) ctx.die("--exists requires exactly one reference", .{});
            const v = s.raw(p[0]) catch |e| report(ctx, if (e == error.IsDir) "failed to look up reference: Is a directory" else "failed to look up reference: Invalid argument");
            if (v.oid == null and v.target == null) {
                try ctx.err.writeAll("error: reference does not exist\n");
                ctx.exit(2);
            }
        },
        .verify => {
            if (p.len == 0) ctx.die("--verify requires a reference", .{});
            for (p) |name| {
                const ref = s.follow(name) catch refs.Ref{ .name = name, .value = .{} };
                if (!refs.valid(name, true, false) or ref.value.oid == null) {
                    if (opts.quiet) ctx.exit(1);
                    ctx.die("'{s}' - not a valid ref", .{name});
                }
                try opts.print(ctx, &r, .{ .name = name, .value = ref.value });
            }
        },
        .list => {
            var found = false;
            if (head) {
                if (s.follow("HEAD")) |ref| {
                    if (ref.value.oid != null) {
                        try opts.print(ctx, &r, .{ .name = "HEAD", .value = ref.value });
                        found = true;
                    }
                } else |_| {}
            }
            const all = s.list() catch |e| ctx.die("unable to read refs: {t}", .{e});
            for (all) |ref| {
                if (!opts.matches(ref.name, p)) continue;
                try opts.print(ctx, &r, ref);
                found = true;
            }
            if (!found) ctx.exit(1);
        },
    }
}

fn verifyFailed(ctx: *Ctx, quiet: bool) noreturn {
    if (quiet) ctx.exit(1);
    ctx.die("Needed a single revision", .{});
}

pub fn repoInfo(ctx: *Ctx, s: *refs.Store, a: Str, path: ?Str) !Str {
    const r = s.repo;
    const cfg = try refs.readConfig(r);
    const cwd = try std.process.currentPathAlloc(ctx.io, ctx.gpa);
    const wt_env = ctx.env.get("GIT_WORK_TREE");
    const bare = wt_env == null and r.common == null and refs.boolean(cfg.get("core", "bare"), ctx.env.get("GIT_DIR") == null and !eq(std.fs.path.basename(r.path), ".git"));
    const root = if (wt_env) |w| try std.fs.path.resolve(ctx.gpa, &.{ cwd, w }) else if (cfg.get("core", "worktree")) |wt| try std.fs.path.resolve(ctx.gpa, &.{ r.path, wt }) else if (ctx.env.contains("GIT_DIR")) cwd else r.gitfile_root orelse std.fs.path.dirname(r.path) orelse "/";
    const in_git = eq(cwd, r.path) or starts(cwd, s.fmt("{s}/", .{r.path}));
    const inside = !bare and (eq(cwd, root) or starts(cwd, s.fmt("{s}/", .{root}))) and (!in_git or wt_env != null or cfg.get("core", "worktree") != null);
    if (eq(a, "--absolute-git-dir")) return r.path;
    if (eq(a, "--git-common-dir")) {
        if (r.common) |c| return ctx.env.get("GIT_COMMON_DIR") orelse c.path;
    }
    if (eq(a, "--git-dir") or eq(a, "--git-common-dir")) return ctx.env.get("GIT_DIR") orelse if (eq(cwd, r.path)) "." else if (inside and eq(root, cwd) and eq(std.fs.path.dirname(r.path) orelse "", cwd)) ".git" else r.path;
    if (eq(a, "--is-bare-repository")) return if (bare) "true" else "false";
    if (eq(a, "--is-inside-work-tree")) return if (inside) "true" else "false";
    if (eq(a, "--is-inside-git-dir")) return if (in_git) "true" else "false";
    if (eq(a, "--show-toplevel")) {
        if (bare or (!inside and wt_env == null and cfg.get("core", "worktree") == null)) ctx.die("this operation must be run in a work tree", .{});
        return root;
    }
    if (eq(a, "--show-prefix")) return if (inside and !eq(root, cwd)) s.fmt("{s}/", .{try std.fs.path.relative(ctx.gpa, cwd, ctx.env, root, cwd)}) else "";
    if (r.common) |c| {
        const base = if (@import("refs_worktree.zig").sharedPath(path.?)) c.path else r.path;
        return std.fs.path.join(ctx.gpa, &.{ base, path.? });
    }
    const rel = try std.fs.path.relative(ctx.gpa, cwd, ctx.env, cwd, r.path);
    return std.fs.path.join(ctx.gpa, &.{ rel, path.? });
}

pub fn revParse(ctx: *Ctx, args: Args) !void {
    var r = ctx.openRepo();
    defer r.deinit();
    var s: refs.Store = .{ .repo = &r };
    var verify = false;
    var quiet = false;
    var symbolic_output = false;
    var abbrev_ref = false;
    var length: usize = 64;
    var options = true;
    var default: ?Str = null;
    var revisions: std.ArrayList(Str) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!options or !starts(a, "-")) {
            try revisions.append(ctx.gpa, a);
        } else if (eq(a, "--verify")) {
            verify = true;
        } else if (eq(a, "--end-of-options")) {
            options = false;
        } else if (eq(a, "--default")) {
            i += 1;
            if (i == args.len) ctx.die("--default requires an argument", .{});
            default = args[i];
        } else if (eq(a, "--quiet") or eq(a, "-q")) {
            quiet = true;
        } else if (eq(a, "--short") or starts(a, "--short=")) {
            verify = true;
            length = if (a.len == 7) 7 else std.fmt.parseInt(usize, a[8..], 10) catch 4;
        } else if (eq(a, "--symbolic-full-name") or eq(a, "--abbrev-ref")) {
            symbolic_output = true;
            abbrev_ref = eq(a, "--abbrev-ref");
        } else if (eq(a, "--git-path")) {
            i += 1;
            if (i == args.len) ctx.die("--git-path requires an argument", .{});
            try ctx.out.print("{s}\n", .{try repoInfo(ctx, &s, a, args[i])});
        } else if (eq(a, "--absolute-git-dir") or eq(a, "--git-dir") or eq(a, "--git-common-dir") or eq(a, "--show-toplevel") or eq(a, "--show-prefix") or eq(a, "--is-inside-work-tree") or eq(a, "--is-inside-git-dir") or eq(a, "--is-bare-repository")) {
            try ctx.out.print("{s}\n", .{try repoInfo(ctx, &s, a, null)});
        } else if (!verify) try ctx.out.print("{s}\n", .{a});
    }
    if (revisions.items.len == 0 and default != null) try revisions.append(ctx.gpa, default.?);
    if (verify and revisions.items.len != 1) verifyFailed(ctx, quiet);
    for (revisions.items) |name| {
        var other: ?u2 = null;
        const staged = indexRevision(ctx, &r, name, &other);
        const oid = (if (staged) |o| (o orelse refs.resolve(&r, name, if (quiet and mem.indexOf(u8, name, "@{") != null) null else ctx.err)) else |e| e) catch |e| {
            if (e == error.LogTooShort) ctx.exit(128);
            if (verify) verifyFailed(ctx, quiet);
            try ctx.out.print("{s}\n", .{name});
            if (staged) |_| {} else |_| indexMissing(ctx, name, other);
            std.Io.Dir.cwd().access(ctx.io, name, .{}) catch ctx.die("ambiguous argument '{s}': unknown revision or path not in the working tree.\nUse '--' to separate paths from revisions, like this:\n'git <command> [<revision>...] -- [<file>...]'", .{name});
            continue;
        };
        if (symbolic_output) {
            const match = s.lookup(if (eq(name, "@")) "HEAD" else name) orelse continue;
            if (match.ambiguous) {
                try ctx.err.print("error: refname '{s}' is ambiguous\n", .{name});
                continue;
            }
            try ctx.out.print("{s}\n", .{if (abbrev_ref) s.shorten(match.name) else match.name});
        } else {
            var buf: [64]u8 = undefined;
            try ctx.out.print("{s}\n", .{refs.abbrev(&r, oid, length, &buf)});
        }
    }
}

const Field = union(enum) {
    literal: Str,
    refname: bool,
    symref: bool,
    objectname: usize,
    objecttype,

    fn parse(ctx: *Ctx, atom: Str) Field {
        const colon = mem.indexOfScalar(u8, atom, ':') orelse atom.len;
        const key = atom[0..colon];
        const arg = if (colon < atom.len) atom[colon + 1 ..] else "";
        const short = eq(arg, "short");
        if (eq(key, "objecttype")) {
            if (colon != atom.len) ctx.die("%(objecttype) does not take arguments", .{});
            return .objecttype;
        }
        if (eq(key, "objectname")) {
            if (short) return .{ .objectname = 7 };
            if (arg.len == 0) return .{ .objectname = 64 };
            if (starts(arg, "short=")) {
                if (std.fmt.parseInt(usize, arg[6..], 10)) |n| return .{ .objectname = n } else |_| {}
            }
        } else if (eq(key, "symref") or eq(key, "refname")) {
            if (short or arg.len == 0) return if (eq(key, "symref")) .{ .symref = short } else .{ .refname = short };
        } else ctx.die("unknown field name: {s}", .{atom});
        ctx.die("unrecognized %({s}) argument: {s}", .{ key, arg });
    }

    fn print(field: Field, ctx: *Ctx, s: *refs.Store, ref: refs.Ref) !void {
        var buf: [64]u8 = undefined;
        const oid = ref.value.oid.?;
        const text = switch (field) {
            .literal => |value| value,
            .objectname => |n| refs.abbrev(s.repo, oid, n, &buf),
            .objecttype => blk: {
                const hdr = s.repo.readHeader(&oid) catch ctx.die("missing object {s} for {s}", .{ oid.hex(&buf), ref.name });
                break :blk @tagName(hdr.kind);
            },
            .refname => |short| if (short) s.shorten(ref.name) else ref.name,
            .symref => |short| blk: {
                const target = ref.value.target orelse return;
                break :blk if (short) s.shorten(target) else target;
            },
        };
        try ctx.out.writeAll(text);
    }
};

fn fields(ctx: *Ctx, format: Str) ![]Field {
    var result: std.ArrayList(Field) = .empty;
    var literal: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < format.len) : (i += 1) {
        if (format[i] == '%' and i + 1 < format.len) {
            if (format[i + 1] == '(') {
                const end = mem.indexOfScalarPos(u8, format, i + 2, ')') orelse ctx.usage("git for-each-ref [<options>] [<pattern>]");
                if (literal.items.len != 0) try result.append(ctx.gpa, .{ .literal = try literal.toOwnedSlice(ctx.gpa) });
                try result.append(ctx.gpa, Field.parse(ctx, format[i + 2 .. end]));
                i = end;
                continue;
            }
            if (format[i + 1] == '%') {
                i += 1;
            } else if (i + 2 < format.len and std.ascii.isHex(format[i + 1]) and std.ascii.isHex(format[i + 2])) {
                try literal.append(ctx.gpa, try std.fmt.parseInt(u8, format[i + 1 ..][0..2], 16));
                i += 2;
                continue;
            }
        }
        try literal.append(ctx.gpa, format[i]);
    }
    if (literal.items.len != 0) try result.append(ctx.gpa, .{ .literal = literal.items });
    return result.items;
}

fn charClass(set: Str, c: u8) bool {
    const invert = starts(set, "!") or starts(set, "^");
    var i: usize = @intFromBool(invert);
    while (i < set.len) : (i += 1) {
        if (i + 2 < set.len and set[i + 1] == '-') {
            if (c >= set[i] and c <= set[i + 2]) return !invert;
            i += 2;
        } else if (c == set[i]) return !invert;
    }
    return invert;
}

// Track matching prefixes without recursive backtracking. '*' stays within
// a component. A whole '**' component can consume directory separators too.
pub fn matchesRef(gpa: mem.Allocator, name: Str, p: Str) !bool {
    if (mem.indexOfAny(u8, p, "*?[") == null)
        return starts(name, p) and (name.len == p.len or mem.endsWith(u8, p, "/") or name[p.len] == '/');
    const state = try gpa.alloc(bool, name.len + 1);
    defer gpa.free(state);
    @memset(state, false);
    state[0] = true;
    var i: usize = 0;
    while (i < p.len) : (i += 1) {
        const c = p[i];
        if (c == '*') {
            const all = (i == 0 or p[i - 1] == '/') and starts(p[i..], "**") and (i + 2 == p.len or p[i + 2] == '/');
            const dirs = all and i + 2 < p.len;
            if (all) i += if (dirs) @as(usize, 2) else 1;
            var active = false;
            for (name, 0..) |ch, j| {
                active = (active or state[j]) and (all or ch != '/');
                state[j + 1] = state[j + 1] or (active and (!dirs or ch == '/'));
            }
            continue;
        }
        const end = if (c == '[') mem.indexOfScalarPos(u8, p, i + 1, ']') else null;
        var j = name.len;
        while (j > 0) : (j -= 1) {
            const ch = name[j - 1];
            const ok = if (end) |k| ch != '/' and charClass(p[i + 1 .. k], ch) else if (c == '?') ch != '/' else c == ch;
            state[j] = state[j - 1] and ok;
        }
        state[0] = false;
        if (end) |k| i = k;
    }
    return state[name.len];
}

pub fn forEach(ctx: *Ctx, args: Args) !void {
    var r = ctx.openRepo();
    defer r.deinit();
    var s: refs.Store = .{ .repo = &r };
    var patterns: std.ArrayList(Str) = .empty;
    var format: Str = "%(objectname) %(objecttype)\t%(refname)";
    var reverse = false;
    var options = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!options or !starts(a, "-")) {
            try patterns.append(ctx.gpa, a);
        } else if (eq(a, "--")) {
            options = false;
        } else if (starts(a, "--format=")) {
            format = a[9..];
        } else if (eq(a, "--format") and i + 1 < args.len) {
            i += 1;
            format = args[i];
        } else if (eq(a, "--sort=refname") or eq(a, "--sort=-refname")) {
            reverse = eq(a, "--sort=-refname");
        } else ctx.usage("git for-each-ref [<options>] [<pattern>]");
    }
    const tokens = try fields(ctx, format);
    const all = s.list() catch |e| ctx.die("unable to read refs: {t}", .{e});
    if (reverse) mem.reverse(refs.Ref, all);
    for (all) |ref| {
        if (ref.value.oid.?.eql(.{ .algo = r.algo })) {
            try ctx.err.print("warning: ignoring broken ref {s}\n", .{ref.name});
            continue;
        }
        if (patterns.items.len != 0) {
            for (patterns.items) |pat| {
                if (try matchesRef(ctx.gpa, ref.name, pat)) break;
            } else continue;
        }
        for (tokens) |token| try token.print(ctx, &s, ref);
        try ctx.out.writeByte('\n');
    }
}
