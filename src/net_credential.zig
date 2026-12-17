//! Credential protocol, helper selection and the plaintext store.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Config = @import("config.zig").Config;
const t = @import("transport.zig");
const eq = t.eq;
const starts = t.starts;
const fmt = t.fmt;
const Str = []const u8;
const equal = std.ascii.eqlIgnoreCase;
fn cwd() std.Io.Dir {
    return std.Io.Dir.cwd();
}
const fields = .{ "protocol", "host", "path", "username", "password", "oauth_refresh_token", "password_expiry_utc" };

fn decode(c: *Ctx, s: Str) !Str {
    const value = std.Uri.percentDecodeInPlace(try c.gpa.dupe(u8, s));
    if (std.mem.indexOfAny(u8, value, "\n\x00") != null) return error.BadCredential;
    return value;
}

pub const Credential = struct {
    protocol: ?Str = null,
    host: ?Str = null,
    path: ?Str = null,
    username: ?Str = null,
    password: ?Str = null,
    password_expiry_utc: ?Str = null,
    oauth_refresh_token: ?Str = null,
    quit: bool = false,
    auth: std.ArrayList(Str) = .empty,

    pub fn url(c: *Ctx, raw: Str, partial: bool) !Credential {
        var cred: Credential = .{};
        var s = raw;
        if (std.mem.indexOf(u8, s, "://")) |i| {
            if (i == 0) return error.BadCredential;
            cred.protocol = s[0..i];
            s = s[i + 3 ..];
        } else if (!partial) return error.BadCredential;
        const pos = std.mem.indexOfAny(u8, s, "/?#") orelse s.len;
        var host = s[0..pos];
        const path = std.mem.trim(u8, s[pos..], "/");
        if (path.len != 0) cred.path = try decode(c, path);
        if (std.mem.indexOfScalar(u8, host, '@')) |at| {
            const user = std.mem.sliceTo(host[0..at], ':');
            cred.username = try decode(c, user);
            if (user.len < at) cred.password = try decode(c, host[user.len + 1 .. at]);
            host = host[at + 1 ..];
        }
        if (host.len != 0 or !partial) cred.host = try decode(c, host);
        return cred;
    }
    pub fn parse(self: *Credential, c: *Ctx, bytes: Str) !void {
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            if (line.len == 0) break;
            const key = std.mem.sliceTo(line, '=');
            if (key.len == line.len or std.mem.indexOfScalar(u8, line, 0) != null) return error.BadCredential;
            const value = line[key.len + 1 ..];
            if (eq(key, "url")) {
                self.* = url(c, value, false) catch {
                    if (std.mem.indexOfScalar(u8, value, '@') != null) c.die("credential url cannot be parsed", .{});
                    if (std.ascii.indexOfIgnoreCase(value, "%0a") != null) try c.err.print("warning: url contains a newline in its path component: {s}\n", .{value});
                    c.die("credential url cannot be parsed: {s}", .{value});
                };
            } else if (eq(key, "quit")) self.quit = @import("refs.zig").boolean(value, false) else if (eq(key, "wwwauth[]")) {
                if (value.len == 0) self.auth.clearRetainingCapacity() else try self.auth.append(c.gpa, value);
            } else inline for (fields) |field| {
                if (eq(key, field)) @field(self, field) = value;
            }
        }
    }
    pub fn write(self: Credential, w: *std.Io.Writer) !void {
        inline for (fields) |field| {
            if (@field(self, field)) |value| {
                if (std.mem.indexOfAny(u8, value, "\x00\n") != null) return error.BadCredential;
                try w.print(field ++ "={s}\n", .{value});
            }
        }
        for (self.auth.items) |value| try w.print("wwwauth[]={s}\n", .{value});
    }
    pub fn matches(pattern: Credential, other: Credential, config: bool) bool {
        inline for (.{ "protocol", "host", "username", "path" }) |field| {
            if (@field(pattern, field)) |p| {
                const value = @field(other, field) orelse return false;
                const ok = if (config and eq(field, "host")) blk: {
                    if (starts(p, "*.")) break :blk value.len >= p.len and std.ascii.endsWithIgnoreCase(value, p[1..]) and std.mem.indexOfScalar(u8, value, '.') == value.len - p.len + 1;
                    break :blk equal(p, value);
                } else if (config and eq(field, "path")) starts(value, p) and (p.len == value.len or value[p.len] == '/') else eq(value, p);
                if (!ok) return false;
            }
        }
        return true;
    }
    fn expired(self: Credential, c: *Ctx) bool {
        const time = std.fmt.parseInt(i64, self.password_expiry_utc orelse return false, 10) catch return false;
        return time > 0 and time < std.Io.Clock.real.now(c.io).toSeconds();
    }
    fn complete(self: Credential) bool {
        return self.username != null and self.password != null;
    }
    fn ask(self: Credential, c: *Ctx, cfg: *const Config, what: Str) !Str {
        const user = if (self.username) |u| fmt(c, "{s}@", .{u}) else "";
        const path = if (self.path) |p| fmt(c, "/{s}", .{p}) else "";
        const prompt = fmt(c, "{s} for '{s}://{s}{s}{s}'", .{ what, self.protocol.?, user, self.host.?, path });
        const program = c.env.get("GIT_ASKPASS") orelse cfg.get("core", "askpass") orelse c.env.get("SSH_ASKPASS") orelse c.die("could not read {s}: {s}", .{ prompt, if (eq(c.env.get("GIT_TERMINAL_PROMPT") orelse "1", "0")) @as(Str, "terminal prompts disabled") else "No such device or address" });
        var child = try std.process.spawn(c.io, .{ .argv = &.{ program, fmt(c, "{s}: ", .{prompt}) }, .stdin = .ignore, .stdout = .pipe, .environ_map = c.env });
        defer child.kill(c.io);
        var buf: [4096]u8 = undefined;
        var file = child.stdout.?.readerStreaming(c.io, &buf);
        const result = try file.interface.allocRemaining(c.gpa, .limited(65536));
        const term = try child.wait(c.io);
        if (term != .exited or term.exited != 0) return error.AskpassFailed;
        return std.mem.sliceTo(std.mem.sliceTo(result, '\n'), '\r');
    }

    pub fn action(self: *Credential, c: *Ctx, cfg: *const Config, op: Str) !void {
        const get = eq(op, "get");
        if (get and self.complete()) return;
        if (eq(op, "store") and (!self.complete() or self.expired(c))) return;
        if (self.host == null) c.die("refusing to work with credential missing host field", .{});
        if (self.protocol == null) c.die("refusing to work with credential missing protocol field", .{});
        var helpers: std.ArrayList(Str) = .empty;
        var use_path = false;
        const set_user = self.username == null;
        for (cfg.entries.items) |entry| {
            if (!equal(std.mem.sliceTo(entry.section, '.'), "credential")) continue;
            if (entry.section.len > 11) {
                const pattern = url(c, entry.section[11..], true) catch {
                    try c.err.writeAll("warning: skipping credential lookup for key with invalid URL\n");
                    continue;
                };
                if (!pattern.matches(self.*, true)) continue;
            }
            if (equal(entry.key, "helper")) {
                if (entry.value.len == 0) helpers.clearRetainingCapacity() else try helpers.append(c.gpa, entry.value);
            } else if (equal(entry.key, "username") and set_user) self.username = entry.value else if (equal(entry.key, "usehttppath")) use_path = entry.implicit or @import("refs.zig").boolean(entry.value, false);
        }
        if (!use_path and (eq(self.protocol.?, "http") or eq(self.protocol.?, "https"))) self.path = null;
        for (helpers.items) |helper| {
            if (eq(helper, "store") or starts(helper, "store --file=") or starts(helper, "store --file ")) {
                const file = if (helper.len == 5) null else std.mem.trim(u8, helper[13..], "\"'");
                try self.store(c, file, op);
            } else if (eq(std.mem.sliceTo(helper, ' '), "cache")) {
                const exe = try @import("cli_config.zig").quote(c.gpa, try std.process.executablePathAlloc(c.io, c.gpa));
                try self.external(c, fmt(c, "!{s} credential-{s}", .{ exe, helper }), op);
            } else {
                try self.external(c, helper, op);
            }
            if (get) {
                if (self.expired(c)) {
                    self.password = null;
                    self.password_expiry_utc = null;
                } else if (self.complete()) return;
                if (self.quit) c.die("credential helper '{s}' told us to quit", .{helper});
            }
        }
        if (get) {
            if (self.username == null) self.username = try self.ask(c, cfg, "Username");
            if (self.password == null) self.password = try self.ask(c, cfg, "Password");
        }
    }
    fn external(self: *Credential, c: *Ctx, helper: Str, op: Str) !void {
        const script = if (starts(helper, "!")) helper[1..] else if (starts(helper, "/")) helper else fmt(c, "git-credential-{s}", .{helper});
        var child = try std.process.spawn(c.io, .{ .argv = &.{ "/bin/sh", "-c", fmt(c, "{s} {s}", .{ script, op }) }, .stdin = .pipe, .stdout = .pipe, .environ_map = c.env });
        defer child.kill(c.io);
        var buf: [4096]u8 = undefined;
        var out = child.stdin.?.writerStreaming(c.io, &buf);
        try self.write(&out.interface);
        out.interface.flush() catch {};
        child.stdin.?.close(c.io);
        child.stdin = null;
        var input = child.stdout.?.readerStreaming(c.io, &buf);
        const result = try input.interface.allocRemaining(c.gpa, .limited(1024 * 1024));
        const term = try child.wait(c.io);
        if (term == .exited and term.exited == 0 and eq(op, "get")) try self.parse(c, result);
    }

    fn store(self: *Credential, c: *Ctx, custom: ?Str, op: Str) !void {
        const get = eq(op, "get");
        const erase = eq(op, "erase");
        if (!get and !erase and !eq(op, "store")) return;
        if (!get and !erase and (!self.complete() or self.protocol == null or (self.host == null and self.path == null))) return;
        if (erase and self.host == null and self.path == null and self.protocol == null and self.username == null) return;
        const home = c.env.get("HOME");
        var files: std.ArrayList(Str) = .empty;
        if (custom) |file| try files.append(c.gpa, file) else {
            if (home) |h| try files.append(c.gpa, fmt(c, "{s}/.git-credentials", .{h}));
            if (c.env.get("XDG_CONFIG_HOME")) |xdg| {
                if (xdg.len > 0) try files.append(c.gpa, fmt(c, "{s}/git/credentials", .{xdg}));
            } else if (home) |h| try files.append(c.gpa, fmt(c, "{s}/.config/git/credentials", .{h}));
        }
        if (files.items.len == 0) return error.NoHome;
        for (files.items) |file| {
            cwd().access(c.io, file, .{}) catch continue;
            if (get) {
                const data = cwd().readFileAlloc(c.io, file, c.gpa, .limited(16 * 1024 * 1024)) catch continue;
                var it = std.mem.splitScalar(u8, data, '\n');
                while (it.next()) |line| if (self.lookup(c, line)) |found| {
                    self.username = found.username;
                    self.password = found.password;
                    return;
                };
            } else if (erase) try self.rewrite(c, file, true) else return self.rewrite(c, file, false);
        }
        if (!get and !erase) try self.rewrite(c, files.items[0], false);
    }
    fn lookup(self: Credential, c: *Ctx, line: Str) ?Credential {
        const entry = url(c, line, false) catch return null;
        if (!entry.complete() or !self.matches(entry, false)) return null;
        return entry;
    }
    fn rewrite(self: Credential, c: *Ctx, path: Str, erase: bool) !void {
        const lock = fmt(c, "{s}.lock", .{path});
        const file = try cwd().createFile(c.io, lock, .{ .exclusive = true, .permissions = @import("repo.zig").permissionsFromMode(0o600) });
        defer file.close(c.io);
        var published = false;
        defer if (!published) cwd().deleteFile(c.io, lock) catch {};
        const data = cwd().readFileAlloc(c.io, path, c.gpa, .limited(16 * 1024 * 1024)) catch |e| switch (e) {
            error.FileNotFound => "",
            error.AccessDenied => if ((try cwd().statFile(c.io, path, .{})).size == 0) "" else return e,
            else => return e,
        };
        var buf: [8192]u8 = undefined;
        var out = file.writerStreaming(c.io, &buf);
        const w = &out.interface;
        if (!erase) {
            try w.print("{s}://", .{self.protocol.?});
            try escape(w, self.username.?, false);
            try w.writeByte(':');
            try escape(w, self.password.?, false);
            try w.writeByte('@');
            try escape(w, self.host orelse "", false);
            if (self.path) |p| {
                try w.writeByte('/');
                try escape(w, p, true);
            }
            try w.writeByte('\n');
        }
        var changed = !erase;
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            if (line.len == 0 and it.index == null) break;
            if (self.lookup(c, line)) |old| {
                if (!erase or self.password == null or eq(old.password.?, self.password.?)) {
                    changed = true;
                    continue;
                }
            }
            try w.print("{s}\n", .{line});
        }
        if (!changed) return;
        try w.flush();
        try cwd().rename(lock, cwd(), path, c.io);
        published = true;
    }
};

fn escape(w: *std.Io.Writer, value: Str, path: bool) !void {
    for (value) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~", ch) != null or (path and std.mem.indexOfScalar(u8, "!#$&'()*+,/:;=?@[]", ch) != null)) try w.writeByte(ch) else try w.print("%{x:0>2}", .{ch});
    }
}

pub fn run(c: *Ctx, cmd: Str, args: []const [:0]const u8) !void {
    var cred: Credential = .{};
    var buf: [65536]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(c.io, &buf);
    var lines: std.Io.Writer.Allocating = .init(c.gpa);
    while (try input.interface.takeDelimiter('\n')) |line| {
        if (line.len == 0) break;
        try lines.writer.print("{s}\n", .{line});
    }
    try cred.parse(c, lines.written());
    if (eq(cmd, "credential-store")) {
        var file: ?Str = null;
        var op: Str = "";
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (starts(arg, "--file=")) file = arg[7..] else if (eq(arg, "--file") and i + 1 < args.len) {
                i += 1;
                file = args[i];
            } else op = arg;
        }
        try cred.store(c, file, op);
        if (eq(op, "get") and cred.complete()) try c.out.print("username={s}\npassword={s}\n", .{ cred.username.?, cred.password.? });
        return;
    }
    if (args.len != 1) return error.Usage;
    const op: Str = if (eq(args[0], "fill")) "get" else if (eq(args[0], "approve")) "store" else if (eq(args[0], "reject")) "erase" else return error.Usage;
    var fail: @import("repo.zig").OpenFailure = .{};
    var repo = @import("repo.zig").open(c.io, c.gpa, c.env, &fail) catch null;
    const cfg = try @import("cmd_config.zig").read(c, if (repo) |*r| r else null);
    try cred.action(c, &cfg, op);
    if (eq(op, "get")) try cred.write(c.out);
}
