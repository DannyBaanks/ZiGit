//! Smart protocol carriers. Arguments derived from a URL never enter the
//! local shell command string. The remote path is quoted for the remote shell.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Config = @import("config.zig").Config;
const t = @import("transport.zig");
const Str = []const u8;
const eq = t.eq;
const starts = t.starts;
const fmt = t.fmt;
const Args = std.ArrayList(Str);
const Env = std.process.Environ.Map;

pub const Endpoint = struct {
    helper_url: ?Str = null,
    scheme: Str = "file",
    path: Str,
    host: Str = "",
    port: ?Str = null,

    pub fn parse(c: *Ctx, url: Str) !Endpoint {
        const prefix = std.mem.sliceTo(url, '/');
        const colon = std.mem.indexOfScalar(u8, prefix, ':') orelse return .{ .path = url };
        if (starts(url[colon..], "::") and !starts(url, "[")) return @import("wire_helper.zig").endpoint(url[0..colon], url, url[colon + 2 ..]);
        const uri = starts(url[colon..], "://");
        if (!uri and std.mem.indexOfScalar(u8, url, '/') == null) {
            if (std.Io.Dir.cwd().statFile(c.io, url, .{})) |st| {
                if (st.kind == .directory) return .{ .path = fmt(c, "./{s}", .{url}) };
            } else |_| {}
        }
        const scheme = if (uri) url[0..colon] else "ssh";
        if (eq(scheme, "file")) return .{ .path = url };
        if (eq(scheme, "http") or eq(scheme, "https")) {
            if (std.mem.indexOfAny(u8, url, "\r\n") != null) return error.BadPath;
            _ = try std.Uri.parse(url);
            return .{ .scheme = scheme, .path = url };
        }
        if (!eq(scheme, "git") and !eq(scheme, "ssh") and !eq(scheme, "git+ssh") and !eq(scheme, "ssh+git")) return @import("wire_helper.zig").endpoint(scheme, url, url);
        const rest = if (uri) std.Uri.percentDecodeInPlace(try c.gpa.dupe(u8, url[colon + 3 ..])) else url;
        if (std.mem.indexOfScalar(u8, rest, 0) != null) return error.BadPath;
        const end = if (uri) std.mem.indexOfScalar(u8, rest, '/') orelse return error.BadPath else if (std.mem.indexOf(u8, prefix, "]:")) |i| i + 1 else colon;
        var host = rest[0..end];
        var path = rest[end + @intFromBool(!uri) ..];
        if (starts(path, "/~")) path = path[1..];
        var port: ?Str = null;
        const bracket = std.mem.indexOfScalar(u8, host, ']');
        if (uri) if (std.mem.lastIndexOfScalar(u8, host, ':')) |idx| {
            if (if (bracket) |b| idx > b else std.mem.indexOfScalar(u8, host, ':') == idx) {
                if (idx + 1 < host.len) {
                    port = host[idx + 1 ..];
                    _ = try std.fmt.parseInt(u16, port.?, 10);
                }
                host = host[0..idx];
            }
        };
        if (std.mem.indexOfScalar(u8, host, '[')) |i| {
            if (!std.mem.endsWith(u8, host, "]")) return error.BadHost;
            host = fmt(c, "{s}{s}", .{ host[0..i], host[i + 1 .. host.len - 1] });
        }
        if (!uri and bracket != null and std.mem.countScalar(u8, host, ':') == 1) {
            const i = std.mem.indexOfScalar(u8, host, ':').?;
            port = host[i + 1 ..];
            _ = try std.fmt.parseInt(u16, port.?, 10);
            host = host[0..i];
        }
        if (host.len == 0 or host[0] == '-' or std.mem.indexOfAny(u8, host, "\r\n") != null) return error.BadHost;
        if (path.len == 0 or path[0] == '-') return error.BadPath;
        return .{ .scheme = if (eq(scheme, "git")) "git" else "ssh", .path = path, .host = host, .port = port };
    }

    pub fn check(ep: Endpoint, c: *Ctx, cfg: *const Config) void {
        if (c.env.get("GIT_ALLOW_PROTOCOL")) |list| {
            var it = std.mem.splitScalar(u8, list, ':');
            while (it.next()) |allowed| if (eq(allowed, ep.scheme)) return;
        } else {
            const policy = cfg.get(fmt(c, "protocol.{s}", .{ep.scheme}), "allow") orelse cfg.get("protocol", "allow") orelse if (eq(ep.scheme, "ext")) @as(Str, "never") else if (ep.helper_url != null or eq(ep.scheme, "file")) @as(Str, "user") else "always";
            if (eq(policy, "always") or (eq(policy, "user") and !eq(c.env.get("GIT_PROTOCOL_FROM_USER") orelse "1", "0"))) return;
        }
        c.die("transport '{s}' not allowed", .{ep.scheme});
    }
};

pub fn version(c: *Ctx, cfg: *const Config, push: bool) Str {
    const v = cfg.get("protocol", "version") orelse c.env.get("GIT_TEST_PROTOCOL_VERSION") orelse "2";
    if (eq(v, "1")) return "version=1";
    if (eq(v, "2")) return if (push) "" else "version=2";
    if (!eq(v, "0")) c.die("unknown value for config 'protocol.version': {s}", .{v});
    return "";
}

fn quote(c: *Ctx, path: Str) !Str {
    var buf: std.Io.Writer.Allocating = .init(c.gpa);
    try buf.writer.writeByte('\'');
    for (path) |ch| {
        if (ch == '\'' or ch == '!') try buf.writer.print("'\\{c}'", .{ch}) else try buf.writer.writeByte(ch);
    }
    try buf.writer.writeByte('\'');
    return buf.written();
}

const Variant = enum { ssh, plink, putty, tortoiseplink, simple, auto };
fn variant(name: Str, fallback: Variant) Variant {
    inline for (std.meta.fields(Variant)) |field| if (std.ascii.eqlIgnoreCase(name, field.name)) return @enumFromInt(field.value);
    return fallback;
}
fn ssh(c: *Ctx, cfg: *const Config, ep: Endpoint, service: Str, env: *Env, proto: Str, family: ?Str) ![]const Str {
    const shell = c.env.get("GIT_SSH_COMMAND") orelse cfg.get("core", "sshCommand");
    const command = shell orelse c.env.get("GIT_SSH") orelse "ssh";
    var args: Args = .empty;
    const a = c.gpa;
    var executable = command;
    if (shell != null) {
        try args.appendSlice(a, &.{ "/bin/sh", "-c", fmt(c, "{s} \"$@\"", .{command}), command });
        executable = if (starts(command, "'") or starts(command, "\"")) command[1..(std.mem.indexOfScalarPos(u8, command, 1, command[0]) orelse command.len)] else std.mem.sliceTo(command, ' ');
    } else try args.append(a, command);
    var kind = variant(c.env.get("GIT_SSH_VARIANT") orelse cfg.get("ssh", "variant") orelse "auto", .ssh);
    if (kind == .auto) {
        const base = std.fs.path.basename(executable);
        kind = variant(if (std.ascii.endsWithIgnoreCase(base, ".exe")) base[0 .. base.len - 4] else base, .auto);
    }
    const mark = args.items.len;
    if (kind == .auto) try args.append(a, "-G");
    if ((kind == .ssh or kind == .auto) and proto.len != 0) {
        try env.put("GIT_PROTOCOL", proto);
        try args.appendSlice(a, &.{ "-o", "SendEnv=GIT_PROTOCOL" });
    }
    if (family) |f| try args.append(a, f);
    if (kind == .tortoiseplink) try args.append(a, "-batch");
    if (ep.port) |p| try args.appendSlice(a, &.{ if (kind == .auto or kind == .ssh) "-p" else "-P", p });
    try args.append(a, ep.host);
    if (kind == .auto) {
        var probe = try std.process.spawn(c.io, .{ .argv = args.items, .environ_map = env, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        const result = try probe.wait(c.io);
        if (result == .exited and result.exited == 0) {
            _ = args.orderedRemove(mark);
        } else {
            kind = .simple;
            _ = env.swapRemove("GIT_PROTOCOL");
            args.shrinkRetainingCapacity(mark);
            try args.append(a, ep.host);
        }
    }
    if (kind == .simple) {
        if (family) |f| c.die("ssh variant 'simple' does not support {s}", .{f});
        if (ep.port != null) c.die("ssh variant 'simple' does not support setting port", .{});
    }
    try args.append(a, fmt(c, "{s} {s}", .{ service, try quote(c, ep.path) }));
    return args.items;
}

pub const Connection = struct {
    c: *Ctx,
    borrowed: bool = false,
    child: std.process.Child = undefined,
    http: ?*@import("net_http.zig").Session = null,
    socket: ?std.Io.net.Stream = null,
    r: *std.Io.Reader,
    w: *std.Io.Writer,

    pub fn open(c: *Ctx, cfg: *const Config, ep: Endpoint, program: ?Str, push: bool, family: ?Str, verbose: bool, cmd: Str) !Connection {
        const a = c.gpa;
        const archive = eq(cmd, "upload-archive");
        const service: Str = if (archive) "upload-archive" else if (push) "receive-pack" else "upload-pack";
        if (ep.helper_url != null) {
            var helper_env = try c.env.clone(a);
            _ = helper_env.swapRemove("GIT_PROTOCOL");
            return @import("wire_helper.zig").open(c, ep, service, &helper_env);
        }
        if (eq(ep.scheme, "http") or eq(ep.scheme, "https")) {
            const session = try @import("net_http.zig").Session.open(c, cfg, ep.path, fmt(c, "git-{s}", .{service}), version(c, cfg, push));
            return .{ .c = c, .http = session, .r = &session.response, .w = &session.request.writer };
        }
        if (eq(ep.scheme, "git")) {
            if (std.mem.indexOfAny(u8, ep.path, "\n\r") != null) c.die("newline is forbidden in git:// repositories", .{});
            const proto = if (archive) "" else version(c, cfg, push);
            const port = if (ep.port) |p| try std.fmt.parseInt(u16, p, 10) else 9418;
            var conn = if (c.env.get("GIT_PROXY_COMMAND")) |proxy|
                try pipes(c, &.{ proxy, ep.host, fmt(c, "{d}", .{port}) }, c.env)
            else
                try tcp(c, ep, port, verbose);
            errdefer conn.close();
            const host = c.env.get("GIT_OVERRIDE_VIRTUAL_HOST") orelse if (ep.port) |p| fmt(c, "{s}:{s}", .{ ep.host, p }) else ep.host;
            const extra = if (proto.len == 0) "" else fmt(c, "\x00{s}\x00", .{proto});
            const handshake = fmt(c, "git-{s} {s}\x00host={s}\x00{s}", .{ service, ep.path, host, extra });
            try @import("pktline.zig").write(conn.w, handshake);
            trace(c, cmd, '>', handshake);
            try conn.w.flush();
            return conn;
        }
        var env = try c.env.clone(a);
        for ([_]Str{ "GIT_DIR", "GIT_WORK_TREE", "GIT_PROTOCOL" }) |key| _ = env.swapRemove(key);
        if (eq(ep.scheme, "file") and (cfg.get("protocol", "version") != null or eq(cmd, "fetch-pack"))) {
            const protocol = if (eq(c.env.get("GIT_TEST_PROTOCOL_VERSION") orelse "2", "") and cfg.get("protocol", "version") == null) "version=2" else version(c, cfg, push);
            if (protocol.len > 0) try env.put("GIT_PROTOCOL", protocol);
        }
        const argv: []const Str = if (eq(ep.scheme, "ssh")) try ssh(c, cfg, ep, program orelse fmt(c, "git-{s}", .{service}), &env, if (archive) "" else version(c, cfg, push), family) else if (program) |exe| &.{ exe, ep.path } else &.{ try std.process.executablePathAlloc(c.io, a), service, ep.path };
        return pipes(c, argv, &env);
    }
    fn tcp(c: *Ctx, ep: Endpoint, port: u16, verbose: bool) !Connection {
        const a = c.gpa;
        if (verbose) try c.err.print("Looking up {s} ... done.\nConnecting to {s} (port {d}) ... ", .{ ep.host, ep.host, port });
        const opts: std.Io.net.IpAddress.ConnectOptions = .{ .mode = .stream };
        const socket = if (std.Io.net.IpAddress.parse(ep.host, port)) |addr| try addr.connect(c.io, opts) else |_| try (try std.Io.net.HostName.init(ep.host)).connect(c.io, port, opts);
        errdefer socket.close(c.io);
        if (verbose) try c.err.writeAll("done.\n");
        const reader = try a.create(std.Io.net.Stream.Reader);
        reader.* = socket.reader(c.io, try a.alloc(u8, 8192));
        const writer = try a.create(std.Io.net.Stream.Writer);
        writer.* = socket.writer(c.io, try a.alloc(u8, 8192));
        return .{ .c = c, .socket = socket, .r = &reader.interface, .w = &writer.interface };
    }
    pub fn pipes(c: *Ctx, argv: []const Str, env: *const Env) !Connection {
        const a = c.gpa;
        var child = try std.process.spawn(c.io, .{ .argv = argv, .stdin = .pipe, .stdout = .pipe, .environ_map = env });
        errdefer child.kill(c.io);
        const reader = try a.create(std.Io.File.Reader);
        reader.* = child.stdout.?.readerStreaming(c.io, try a.alloc(u8, 8192));
        const writer = try a.create(std.Io.File.Writer);
        writer.* = child.stdin.?.writerStreaming(c.io, try a.alloc(u8, 8192));
        return .{ .c = c, .child = child, .r = &reader.interface, .w = &writer.interface };
    }
    pub fn close(self: *Connection) void {
        if (self.borrowed) return;
        if (self.http) |session| return session.client.deinit();
        if (self.socket) |socket| return socket.close(self.c.io);
        self.child.kill(self.c.io);
    }
    pub fn closeInput(self: *Connection) !void {
        try self.w.flush();
        if (self.borrowed) return;
        if (self.http) |session| return session.post();
        if (self.socket) |socket| return socket.shutdown(self.c.io, .send);
        self.child.stdin.?.close(self.c.io);
        self.child.stdin = null;
    }
    pub fn finish(self: *Connection) !void {
        if (self.borrowed or self.socket != null or self.http != null) return self.w.flush();
        if (self.child.stdin != null) try self.closeInput();
        const term = try self.child.wait(self.c.io);
        if (term != .exited or term.exited != 0) return error.RemoteFailure;
    }
};

// Only trace the connection handshake, never a pack or HTTP credentials.
pub fn trace(c: *Ctx, cmd: Str, direction: u8, packet: Str) void {
    const dest = c.env.get("GIT_TRACE_PACKET") orelse return;
    if (dest.len == 0 or eq(dest, "0")) return;
    const data = std.mem.replaceOwned(u8, c.gpa, packet, "\x00", "\\0") catch return;
    const line = fmt(c, "packet: {s}{c} {s}\n", .{ cmd, direction, data });
    if (dest[0] != '/') {
        c.err.writeAll(line) catch {};
        c.err.flush() catch {};
        return;
    }
    const file = std.Io.Dir.cwd().createFile(c.io, dest, .{ .truncate = false }) catch return;
    defer file.close(c.io);
    file.writePositionalAll(c.io, line, file.length(c.io) catch return) catch {};
}
