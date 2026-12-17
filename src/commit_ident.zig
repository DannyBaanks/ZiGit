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
    const mailmap = try @import("sign_mailmap.zig").Map.discover(ctx);
    for (try walk.walk(.{})) |rec| {
        const id = mailmap.apply(rec.author);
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

const User = struct { login: Str, name: Str, bogus: bool };
fn user(ctx: *Ctx) User {
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, "/etc/passwd", ctx.gpa, .limited(4 << 20)) catch "";
    var lines = mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = mem.splitScalar(u8, line, ':');
        const login = fields.next() orelse continue;
        _ = fields.next();
        const uid = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
        if (@import("builtin").os.tag != .linux or uid != linux.getuid()) continue;
        _ = fields.next();
        const info = fields.next() orelse "";
        return .{ .login = login, .name = info[0 .. mem.indexOfScalar(u8, info, ',') orelse info.len], .bogus = false };
    }
    return .{ .login = "unknown", .name = "Unknown", .bogus = true };
}

/// git's copy_gecos: gecos field up to the first comma, '&' expands to the
/// capitalised login name.
fn gecos(a: mem.Allocator, u: User) !Str {
    var out: std.ArrayList(u8) = .empty;
    for (u.name) |ch| {
        if (ch == '&') {
            if (u.login.len != 0) {
                try out.append(a, std.ascii.toUpper(u.login[0]));
                try out.appendSlice(a, u.login[1..]);
            }
        } else try out.append(a, ch);
    }
    return out.items;
}

/// git's add_domainname: gethostname; if it has no dot, canonical name lookup
/// (getaddrinfo with AI_CANONNAME); if that has no dot either, "<host>.(none)"
/// and the address is bogus.
fn domainName(ctx: *Ctx) struct { host: Str, bogus: bool } {
    if (@import("builtin").os.tag != .linux) return .{ .host = "localhost.(none)", .bogus = true };
    var uts: linux.utsname = undefined;
    const host: Str = if (linux.uname(&uts) == 0) (ctx.gpa.dupe(u8, mem.sliceTo(&uts.nodename, 0)) catch "localhost") else "localhost";
    if (mem.indexOfScalar(u8, host, '.') != null) return .{ .host = host, .bogus = false };
    if (canonicalName(ctx, host)) |canon| return .{ .host = canon, .bogus = false };
    return .{ .host = fmt(ctx.gpa, "{s}.(none)", .{host}) catch host, .bogus = true };
}

/// git's canonical_name: resolve the short hostname and take the canonical
/// name if it contains a dot. Degrades to failure without network, like git.
fn canonicalName(ctx: *Ctx, host: Str) ?Str {
    const HostName = std.Io.net.HostName;
    const hn = HostName.init(host) catch return null;
    var canon_buf: [HostName.max_len]u8 = undefined;
    var results_buf: [16]HostName.LookupResult = undefined;
    var resolved: std.Io.Queue(HostName.LookupResult) = .init(&results_buf);
    var canon: ?Str = null;
    HostName.lookup(hn, ctx.io, &resolved, .{ .port = 0, .canonical_name_buffer = &canon_buf }) catch return null;
    while (resolved.getOneUncancelable(ctx.io)) |result| switch (result) {
        .canonical_name => |name| canon = name.bytes,
        .address => {},
    } else |_| {}
    const name = canon orelse return null;
    if (mem.indexOfScalar(u8, name, '.') == null) return null;
    return ctx.gpa.dupe(u8, name) catch null;
}

fn unknown(ctx: *Ctx, comptime who: Str) !void {
    try ctx.err.print("{s} identity unknown\n\n*** Please tell me who you are.\n\nRun\n\n  git config --global user.email \"you@example.com\"\n  git config --global user.name \"Your Name\"\n\nto set your account's default identity.\nOmit --global to set the identity only in this repository.\n\n", .{if (comptime mem.eql(u8, who, "AUTHOR")) "Author" else "Committer"});
}

/// git's ident_default_email: EMAIL env, else <login>@<domain>.
/// Returns the email and whether it was auto-detected (implicit).
fn defaultEmail(ctx: *Ctx, strict: bool) ?struct { email: Str, implicit: bool, bogus: bool } {
    if (ctx.env.get("EMAIL")) |e| {
        if (e.len != 0) return .{ .email = e, .implicit = false, .bogus = false };
    }
    if (strict) return null;
    const d = domainName(ctx);
    return .{ .email = fmt(ctx.gpa, "{s}@{s}", .{ user(ctx).login, d.host }) catch return null, .implicit = true, .bogus = d.bogus };
}

/// git's ident_default_name: gecos of the passwd entry, trimmed.
fn defaultName(ctx: *Ctx, strict: bool) ?struct { name: Str, implicit: bool } {
    if (strict) return null;
    const u = user(ctx);
    const raw = gecos(ctx.gpa, u) catch return null;
    return .{ .name = mem.trim(u8, raw, " \t\n\x0b\x0c\r"), .implicit = true };
}

pub const Resolved = struct {
    ident: Ident,
    /// git's committer_ident_sufficiently_given(): the email came from config
    /// or the environment, not from auto-detection.
    email_given: bool,
    name_given: bool,
};

pub fn resolve(ctx: *Ctx, cfg: *const Config, comptime who: Str, override: ?Ident, when: ?Str) !Resolved {
    return resolveMode(ctx, cfg, who, override, when, true);
}

pub fn resolveMode(ctx: *Ctx, cfg: *const Config, comptime who: Str, override: ?Ident, when: ?Str, require_identity: bool) !Resolved {
    const a = ctx.gpa;
    const strict = require_identity and refs.boolean(cfg.get("user", "useConfigOnly"), false);
    const name = if (override) |id| id.name else ctx.env.get("GIT_" ++ who ++ "_NAME") orelse cfg.get(who, "name") orelse cfg.get("user", "name");
    const email = if (override) |id| id.email else ctx.env.get("GIT_" ++ who ++ "_EMAIL") orelse cfg.get(who, "email") orelse cfg.get("user", "email");
    var email_given = email != null;
    var name_given = name != null;
    var mail = email;
    var email_bogus = false;
    if (mail == null) {
        if (strict) {
            try unknown(ctx, who);
            try ctx.err.print("fatal: no email was given and auto-detection is disabled\n", .{});
            return error.Reported;
        }
        const d = defaultEmail(ctx, strict) orelse {
            try unknown(ctx, who);
            try ctx.err.print("fatal: unable to auto-detect email address\n", .{});
            return error.Reported;
        };
        mail = d.email;
        email_given = !d.implicit;
        email_bogus = d.bogus;
    }
    if (require_identity and email_bogus) {
        try unknown(ctx, who);
        try ctx.err.print("fatal: unable to auto-detect email address (got '{s}')\n", .{mail.?});
        return error.Reported;
    }
    var who_name = name;
    if (who_name == null) {
        if (strict) {
            try unknown(ctx, who);
            try ctx.err.print("fatal: no name was given and auto-detection is disabled\n", .{});
            return error.Reported;
        }
        const d = defaultName(ctx, strict) orelse {
            try unknown(ctx, who);
            try ctx.err.print("fatal: unable to auto-detect name\n", .{});
            return error.Reported;
        };
        who_name = d.name;
        name_given = !d.implicit;
    }
    const n = try clean(a, who_name.?);
    // Commits use git's IDENT_STRICT: an empty name is always fatal.
    if (require_identity and n.len == 0) {
        try ctx.err.print("fatal: empty ident name (for <{s}>) not allowed\n", .{mail.?});
        return error.Reported;
    }
    who_name = n;
    const raw = when orelse ctx.env.get("GIT_" ++ who ++ "_DATE");
    const timestamp = if (raw) |v| date(ctx, v) catch {
        try ctx.err.print("fatal: invalid date format: {s}\n", .{v});
        return error.Reported;
    } else @import("export_time.zig").now(ctx);
    return .{ .ident = .{ .name = try clean(a, who_name.?), .email = try clean(a, mail.?), .date = timestamp }, .email_given = email_given, .name_given = name_given };
}
