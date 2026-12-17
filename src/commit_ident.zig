//! Identity precedence, Git's raw timestamp form and ISO calendar input.
const std = @import("std");
const linux = std.os.linux;
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const Config = @import("config.zig").Config;
const refs = @import("refs.zig");
const commit = @import("commit.zig");
const dates = @import("log_date.zig");
const log = @import("log.zig");
const Ident = commit.Ident;
const Str = []const u8;
const fmt = std.fmt.allocPrint;

fn date(ctx: *Ctx, raw: Str) !Str {
    const a = ctx.gpa;
    var buf: [64]u8 = undefined;
    if (commit.parseRawDate(raw, &buf)) |text| return a.dupe(u8, text) else |_| {}
    var t = mem.trim(u8, raw, " ");
    if (mem.startsWith(u8, t, "@")) t = t[1..];
    if (t.len >= 9) if (std.fmt.parseInt(u64, t, 10)) |secs| return fmt(a, "{d} +0000", .{secs}) else |_| {};
    var zone: Str = "+0000";
    if (mem.endsWith(u8, t, "Z")) t = t[0 .. t.len - 1] else if (t.len > 10) {
        if (mem.lastIndexOfAny(u8, t[10..], "+-")) |pos| {
            const z = t[pos + 10 ..];
            zone = if (z.len == 6 and z[3] == ':') try mem.concat(a, u8, &.{ z[0..3], z[4..] }) else z;
            t = t[0 .. pos + 10];
        }
    }
    const secs = try @import("refs_date.zig").parse(t);
    const utc = @as(i64, @intCast(secs)) - try dates.offset(zone);
    if (utc < 0) return error.BadDate;
    return fmt(a, "{d} {s}", .{ utc, zone });
}

pub fn lookup(ctx: *Ctx, store: *refs.Store, arg: Str) !Ident {
    if (log.identity(arg)) |who| return who else |_| {}
    var walk = log.Walker{ .repo = store.repo };
    for (try store.list()) |ref| {
        const id = refs.peel(store.repo, ref.value.oid orelse continue, .commit) catch continue;
        try walk.include(id);
    }
    if ((try store.follow("HEAD")).value.oid) |id| try walk.include(id);
    const Regex = @import("config_regex.zig").Regex;
    const regex = Regex.compile(ctx.gpa, try std.ascii.allocLowerString(ctx.gpa, arg)) catch return error.NoAuthor;
    for (try walk.walk(.{})) |rec| {
        const id = rec.author;
        const line = try fmt(ctx.gpa, "{s} <{s}>", .{ id.name, id.email });
        if (regex.matches(try std.ascii.allocLowerString(ctx.gpa, line))) return id;
    }
    return error.NoAuthor;
}

fn clean(a: mem.Allocator, raw: Str) !Str {
    const s = commit.trimCrud(raw);
    var result: std.ArrayList(u8) = .empty;
    for (s) |ch| if (ch != '<' and ch != '>' and ch != '\n') try result.append(a, ch);
    return result.items;
}

const User = struct { login: Str, name: Str };
fn user(ctx: *Ctx) User {
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, "/etc/passwd", ctx.gpa, .limited(4 << 20)) catch "";
    var lines = mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = mem.splitScalar(u8, line, ':');
        const login = fields.next() orelse continue;
        _ = fields.next();
        const uid = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
        if (uid != linux.getuid()) continue;
        _ = fields.next();
        const info = fields.next() orelse "";
        return .{ .login = login, .name = info[0 .. mem.indexOfScalar(u8, info, ',') orelse info.len] };
    }
    return .{ .login = "unknown", .name = "" };
}

fn unknown(ctx: *Ctx, comptime who: Str) !void {
    try ctx.err.print("{s} identity unknown\n\n*** Please tell me who you are.\n\nRun\n\n  git config --global user.email \"you@example.com\"\n  git config --global user.name \"Your Name\"\n\nto set your account's default identity.\nOmit --global to set the identity only in this repository.\n\n", .{if (comptime mem.eql(u8, who, "AUTHOR")) "Author" else "Committer"});
}

pub fn resolve(ctx: *Ctx, cfg: *const Config, comptime who: Str, override: ?Ident, when: ?Str) !Ident {
    const a = ctx.gpa;
    const strict = refs.boolean(cfg.get("user", "useConfigOnly"), false);
    const name = if (override) |id| id.name else ctx.env.get("GIT_" ++ who ++ "_NAME") orelse cfg.get(who, "name") orelse cfg.get("user", "name");
    const email = if (override) |id| id.email else ctx.env.get("GIT_" ++ who ++ "_EMAIL") orelse cfg.get(who, "email") orelse cfg.get("user", "email") orelse if (strict) null else ctx.env.get("EMAIL");
    if (email == null or (strict and name == null)) {
        try unknown(ctx, who);
        if (strict) {
            try ctx.err.print("fatal: no {s} was given and auto-detection is disabled\n", .{if (email == null) @as(Str, "email") else "name"});
        } else {
            var uts: linux.utsname = undefined;
            const host: Str = if (linux.uname(&uts) == 0) mem.sliceTo(&uts.nodename, 0) else "localhost";
            try ctx.err.print("fatal: unable to auto-detect email address (got '{s}@{s}{s}')\n", .{ user(ctx).login, host, if (mem.indexOfScalar(u8, host, '.') == null) @as(Str, ".(none)") else "" });
        }
        return error.Reported;
    }
    const n = try clean(a, name orelse user(ctx).name);
    if (n.len == 0) {
        try ctx.err.print("fatal: empty ident name (for <{s}>) not allowed\n", .{email.?});
        return error.Reported;
    }
    const raw = when orelse ctx.env.get("GIT_" ++ who ++ "_DATE");
    const timestamp = if (raw) |v| date(ctx, v) catch {
        try ctx.err.print("fatal: invalid date format: {s}\n", .{v});
        return error.Reported;
    } else try fmt(a, "{d} +0000", .{dates.now(ctx)});
    return .{ .name = n, .email = try clean(a, email.?), .date = timestamp };
}
