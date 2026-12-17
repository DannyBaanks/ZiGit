const std = @import("std");
const main = @import("main.zig");
const Ctx = main.Ctx;
const refs = @import("refs.zig");
const mem = std.mem;
const Str = []const u8;
const Args = []const [:0]const u8;

fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return mem.startsWith(u8, a, b);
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

fn transaction(ctx: *Ctx, r: *const Repo, msg: Str, force: bool) !refs.Transaction {
    const cfg = try ctx.gpa.create(Config);
    cfg.* = try refs.readConfig(r);
    return .{ .store = .{ .repo = r }, .cfg = cfg, .ident = try ident(ctx, cfg), .msg = msg, .force_log = force };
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
        const value = s.raw(name) catch refs.Value{};
        const immediate = value.target orelse {
            if (quiet) ctx.exit(1);
            ctx.die("ref {s} is not a symbolic ref", .{name});
        };
        const dest = if (recurse) (s.follow(name) catch ctx.die("No such ref: {s}", .{name})).name else immediate;
        return ctx.out.print("{s}\n", .{if (short) s.shorten(dest) else dest});
    }
    var u: refs.Update = .{ .name = name, .no_deref = true };
    if (deleting) {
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

fn repoInfo(ctx: *Ctx, s: *refs.Store, a: Str, path: ?Str) !Str {
    const r = s.repo;
    const cfg = try refs.readConfig(r);
    const cwd = try std.process.currentPathAlloc(ctx.io, ctx.gpa);
    const bare = refs.boolean(cfg.get("core", "bare"), !eq(std.fs.path.basename(r.path), ".git"));
    const root = std.fs.path.dirname(r.path) orelse "/";
    const in_git = eq(cwd, r.path) or starts(cwd, s.fmt("{s}/", .{r.path}));
    const inside = !bare and !in_git;
    if (eq(a, "--absolute-git-dir")) return r.path;
    if (eq(a, "--git-dir")) return ctx.env.get("GIT_DIR") orelse if (eq(cwd, r.path)) "." else if (inside and eq(root, cwd)) ".git" else r.path;
    if (eq(a, "--is-bare-repository")) return if (bare) "true" else "false";
    if (eq(a, "--is-inside-work-tree")) return if (inside) "true" else "false";
    if (eq(a, "--is-inside-git-dir")) return if (in_git) "true" else "false";
    if (eq(a, "--show-toplevel")) {
        if (!inside) ctx.die("this operation must be run in a work tree", .{});
        return root;
    }
    if (eq(a, "--show-prefix")) return if (inside and !eq(root, cwd)) s.fmt("{s}/", .{try std.fs.path.relative(ctx.gpa, cwd, ctx.env, root, cwd)}) else "";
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
        } else if (eq(a, "--absolute-git-dir") or eq(a, "--git-dir") or eq(a, "--show-toplevel") or eq(a, "--show-prefix") or eq(a, "--is-inside-work-tree") or eq(a, "--is-inside-git-dir") or eq(a, "--is-bare-repository")) {
            try ctx.out.print("{s}\n", .{try repoInfo(ctx, &s, a, null)});
        } else if (!verify) try ctx.out.print("{s}\n", .{a});
    }
    if (revisions.items.len == 0 and default != null) try revisions.append(ctx.gpa, default.?);
    if (verify and revisions.items.len != 1) verifyFailed(ctx, quiet);
    for (revisions.items) |name| {
        const oid = refs.resolve(&r, name, if (quiet and mem.indexOf(u8, name, "@{") != null) null else ctx.err) catch |e| {
            if (e == error.LogTooShort) ctx.exit(128);
            if (verify) verifyFailed(ctx, quiet);
            try ctx.out.print("{s}\n", .{name});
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
