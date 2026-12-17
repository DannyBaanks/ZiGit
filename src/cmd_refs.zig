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
        const name = args[1];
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
        break :blk commit.parseRawDate(d, buf) catch ctx.die("invalid date format: {s}", .{d});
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
