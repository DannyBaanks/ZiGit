//! Network entry points. Keep requests on the same pack and ref transaction
//! path used by local clients.
const std = @import("std");
const t = @import("transport.zig");
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const pkt = @import("pktline.zig");
const refs = @import("refs.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = t.eq;
const starts = t.starts;
const fmt = t.fmt;
fn cwd() std.Io.Dir {
    return std.Io.Dir.cwd();
}

pub fn handles(cmd: Str) bool {
    return eq(cmd, "credential") or eq(cmd, "credential-store") or eq(cmd, "daemon") or eq(cmd, "http-backend") or eq(cmd, "http-fetch") or eq(cmd, "http-push");
}
pub fn run(c: *Ctx, cmd: Str, args: Args) !void {
    if (starts(cmd, "credential")) return @import("net_credential.zig").run(c, cmd, args);
    if (eq(cmd, "http-backend")) return @import("net_cgi.zig").run(c);
    if (eq(cmd, "http-fetch")) return @import("http_cmds.zig").runFetch(c, args);
    if (eq(cmd, "http-push")) return @import("http_cmds.zig").runPush(c, args);
    if (eq(cmd, "daemon")) try daemon(c, args);
}

fn inside(path: Str, root: Str) bool {
    return starts(path, root) and (root.len == 1 or path.len == root.len or path[root.len] == '/');
}

pub fn safe(path: Str) bool {
    if (!starts(path, "/") or std.mem.indexOfAny(u8, path, "\r\n\\") != null) return false;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |part| if (part.len == 0 or eq(part, ".") or eq(part, "..")) return false;
    return true;
}

// Resolve both the requested directory and its .git entry before checking
// containment. Remote requests cannot select an arbitrary gitfile target.
pub fn repository(c: *Ctx, base: Str, path: Str, roots: []const Str) !Repo {
    if (!safe(path)) return error.BadPath;
    const root = if (base.len > 0) try cwd().realPathFileAlloc(c.io, base, c.gpa) else "/";
    const name = fmt(c, "{s}{s}", .{ root, path });
    for ([_]Str{ "", "/.git", ".git" }) |suffix| {
        const real = cwd().realPathFileAlloc(c.io, fmt(c, "{s}{s}", .{ name, suffix }), c.gpa) catch continue;
        if (!inside(real, root)) continue;
        if ((cwd().statFile(c.io, real, .{}) catch continue).kind != .directory) continue;
        if (roots.len > 0) {
            for (roots) |dir| {
                if (inside(real, try cwd().realPathFileAlloc(c.io, dir, c.gpa))) break;
            } else continue;
        }
        var repo = t.open(c, real) catch continue;
        if (repo.common != null) {
            repo.deinit();
            continue;
        }
        return repo;
    }
    return error.NoRepo;
}

pub fn exported(c: *Ctx, r: *Repo) bool {
    r.commonDir().access(c.io, "git-daemon-export-ok", .{}) catch return false;
    return true;
}
const Options = struct {
    base: Str = "",
    all: bool = false,
    informative: bool = false,
    enabled: [3]bool = .{ true, false, false },
    override: [3]bool = .{ true, true, true },
    roots: std.ArrayList(Str) = .empty,
    interpolate: ?Str = null,
    fn deny(opt: Options, c: *Ctx, reason: Str, path: Str) !void {
        try pkt.write(c.out, fmt(c, "ERR {s}: {s}", .{ if (opt.informative) reason else "access denied or repository not exported", path }));
        try c.out.flush();
        return error.Denied;
    }
    fn request(opt: Options, c: *Ctx, r: *std.Io.Reader) !void {
        var buf: [pkt.max]u8 = undefined;
        const packet = try pkt.read(r, &buf);
        if (packet != .data) return error.BadRequest;
        var it = std.mem.splitScalar(u8, packet.data, 0);
        const request_line = std.mem.trimEnd(u8, it.next().?, "\n");
        const service = std.mem.sliceTo(request_line, ' ');
        const push = eq(service, "git-receive-pack");
        const archive = eq(service, "git-upload-archive");
        if ((!push and !archive and !eq(service, "git-upload-pack")) or request_line.len <= service.len) return error.BadService;
        const path = request_line[service.len + 1 ..];
        var proto: Str = "";
        var host: Str = "";
        var extra = false;
        while (it.next()) |field| {
            if (field.len == 0) extra = true;
            if (!extra and starts(field, "host=")) host = std.mem.sliceTo(field[5..], ':');
            if (extra and (eq(field, "version=2") or eq(field, "version=1"))) proto = field;
        }
        if (!safe(path)) return opt.deny(c, "no such repository", path);
        var target = path;
        if (if (host.len == 0) null else opt.interpolate) |template| {
            if (!std.mem.endsWith(u8, template, "/%H%D") or host[0] == '.') return opt.deny(c, "no such repository", path);
            for (host) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '.') return opt.deny(c, "no such repository", path);
            target = fmt(c, "/{s}{s}", .{ try std.ascii.allocLowerString(c.gpa, host), path });
        }
        var repo = repository(c, opt.base, target, opt.roots.items) catch return opt.deny(c, "no such repository", path);
        defer repo.deinit();
        if (!opt.all and !exported(c, &repo)) return opt.deny(c, "repository not exported", path);
        const cfg = try refs.readConfig(&repo);
        const idx: usize = if (archive) 2 else @intFromBool(push);
        const enabled = if (opt.override[idx]) refs.boolean(cfg.get("daemon", if (archive) "uploadarchive" else if (push) "receivepack" else "uploadpack"), opt.enabled[idx]) else opt.enabled[idx];
        if (!enabled) return opt.deny(c, "service not enabled", path);
        if (archive) return @import("wire_archive.zig").upload(c, repo.path, r);
        try @import("cmd_transport.zig").serveRepo(c, &repo, r, push, proto, false, false);
    }
};
fn daemon(c: *Ctx, args: Args) !void {
    var opt: Options = .{};
    var port: u16 = 9418;
    var reuse = false;
    var inetd = false;
    var verbose = false;
    var pidfile: ?Str = null;
    for (args) |arg| {
        const key = std.mem.sliceTo(arg, '=');
        const val = arg[@min(key.len + 1, arg.len)..];
        if (eq(arg, "--inetd")) inetd = true else if (eq(arg, "--reuseaddr")) reuse = true else if (eq(arg, "--verbose")) verbose = true else if (eq(arg, "--export-all")) opt.all = true else if (eq(arg, "--informative-errors")) opt.informative = true else if (eq(key, "--listen")) {
            if (!eq(val, "127.0.0.1")) return error.LoopbackOnly;
        } else if (eq(key, "--port")) port = try std.fmt.parseInt(u16, val, 10) else if (eq(key, "--base-path") and val.len != 0) opt.base = val else if (eq(key, "--interpolated-path")) opt.interpolate = val else if (eq(key, "--pid-file")) pidfile = val else if (eq(key, "--enable") or eq(key, "--disable") or eq(key, "--allow-override") or eq(key, "--forbid-override")) {
            const idx: usize = if (eq(val, "receive-pack")) 1 else if (eq(val, "upload-pack")) 0 else if (eq(val, "upload-archive")) 2 else return error.BadService;
            if (std.mem.endsWith(u8, key, "override")) opt.override[idx] = eq(key, "--allow-override") else opt.enabled[idx] = eq(key, "--enable");
        } else if (!starts(arg, "-")) try opt.roots.append(c.gpa, arg) else return error.UnsupportedOption;
    }
    if (opt.interpolate) |template| if (!eq(template, fmt(c, "{s}/%H%D", .{opt.base})) or opt.base.len == 0) return error.BadTemplate;
    var in_buf: [8192]u8 = undefined;
    if (inetd) {
        var file = std.Io.File.stdin().readerStreaming(c.io, &in_buf);
        opt.request(c, &file.interface) catch |e| if (e == error.Denied) c.exit(255) else return e;
        return;
    }
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var server = try addr.listen(c.io, .{ .reuse_address = reuse });
    defer server.deinit(c.io);
    const pid = if (@import("builtin").os.tag == .linux) std.os.linux.getpid() else 0;
    if (pidfile) |path| try cwd().writeFile(c.io, .{ .sub_path = path, .data = fmt(c, "{d}\n", .{pid}) });
    if (verbose) {
        try c.err.print("[{d}] Ready to rumble\n", .{pid});
        try c.err.flush();
    }
    while (true) {
        const socket = try server.accept(c.io);
        defer socket.close(c.io);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var client = c.*;
        client.gpa = arena.allocator();
        var out_buf: [8192]u8 = undefined;
        var input = socket.reader(c.io, &in_buf);
        var output = socket.writer(c.io, &out_buf);
        client.out = &output.interface;
        opt.request(&client, &input.interface) catch |e| {
            if (verbose) try c.err.print("daemon: {t}\n", .{e});
        };
        client.out.flush() catch {};
    }
}
