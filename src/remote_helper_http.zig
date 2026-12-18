//! Line-oriented remote helper control channel. Smart requests share ZiGit's
//! HTTP session, packet framing, pack validation and publication code.
const std = @import("std");
const mem = std.mem;
const t = @import("transport.zig");
const transport = @import("cmd_transport.zig");
const net = @import("net.zig");
const ftp = @import("remote_helper_ftp.zig");
const pkt = @import("pktline.zig");
const Config = @import("config.zig").Config;
const Ctx = @import("main.zig").Ctx;
const Oid = @import("object.zig").Oid;
const Str = []const u8;
const eq = t.eq;

const Options = struct {
    object_format: bool = false,
    connectivity: bool = false,
    depth: u31 = 0,
    send: transport.Options = .{ .quiet = true, .plumbing = true },

    fn set(self: *Options, c: *Ctx, arg: Str) Str {
        const key = mem.sliceTo(arg, ' ');
        const val = if (key.len == arg.len) "true" else arg[key.len + 1 ..];
        const bad = "error invalid value\n";
        if (eq(key, "verbosity")) {
            _ = std.fmt.parseInt(i32, val, 10) catch return bad;
        } else if (eq(key, "depth")) {
            self.depth = std.fmt.parseInt(u31, val, 10) catch return bad;
        } else if (eq(key, "object-format")) {
            if (!eq(val, "true") and !eq(val, "sha1") and !eq(val, "sha256")) c.die("unknown object format '{s}'", .{val});
            self.object_format = true;
        } else if (eq(key, "progress") or eq(key, "dry-run") or eq(key, "atomic") or eq(key, "check-connectivity") or eq(key, "cloning")) {
            const flag = if (eq(val, "true")) true else if (eq(val, "false")) false else return bad;
            if (eq(key, "dry-run")) self.send.dry_run = flag;
            if (eq(key, "atomic")) self.send.atomic = flag;
            if (eq(key, "check-connectivity")) self.connectivity = flag;
        } else return "unsupported\n";
        return "ok\n";
    }
};

fn endpoint(c: *Ctx, url: Str) !net.Endpoint {
    if (!t.starts(url, "https://") and !t.starts(url, "http://")) return error.UnsupportedTransport;
    return net.Endpoint.parse(c, url);
}

fn list(c: *Ctx, cfg: *const Config, url: Str, push: bool, opts: Options) !void {
    if (ftp.matches(url)) return ftp.list(c, cfg, url, opts.object_format);
    var remote = try transport.Remote.start(c, cfg, try endpoint(c, url), .{}, if (push) "push" else "ls-remote");
    defer remote.conn.close();
    if (opts.object_format) try c.out.print(":object-format {s}\n", .{@tagName(remote.algo)});
    for (remote.list.items) |ref| {
        if (eq(ref.name, "HEAD") and remote.head != null)
            try c.out.print("@{s} HEAD\n", .{remote.head.?})
        else
            try c.out.print("{x} {s}\n", .{ ref.id.bytes(), ref.name });
        if (ref.peeled) |id| try c.out.print("{x} {s}^{{}}\n", .{ id.bytes(), ref.name });
    }
    try c.out.writeByte('\n');
}

fn batch(c: *Ctx, cfg: *const Config, url: Str, input: *std.Io.Reader, first: Str, opts: Options) !void {
    const push = t.starts(first, "push ");
    const prefix: Str = if (push) "push " else "fetch ";
    var r = c.openRepo();
    defer r.deinit();
    var specs: std.ArrayList(Str) = .empty;
    var wants: std.ArrayList(Oid) = .empty;
    var line = first;
    while (line.len != 0) {
        if (!t.starts(line, prefix)) return error.BadBatch;
        const arg = line[prefix.len..];
        if (push) {
            const colon = mem.indexOfScalar(u8, arg, ':') orelse return error.BadRefspec;
            if (!@import("refs.zig").valid(arg[colon + 1 ..], false, false)) return error.BadRefspec;
            try specs.append(c.gpa, try c.gpa.dupe(u8, arg));
        } else try wants.append(c.gpa, try Oid.parseHex(r.algo, mem.sliceTo(arg, ' ')));
        line = try input.takeDelimiter('\n') orelse return error.BadBatch;
    }
    var remote = try transport.Remote.start(c, cfg, try endpoint(c, url), opts.send, if (push) "push" else "fetch-pack");
    defer remote.conn.close();
    if (remote.algo != r.algo) return error.ObjectFormatMismatch;
    if (push) {
        try transport.send(c, &remote, &r, opts.send, specs.items, url, null, "");
        for (specs.items) |spec| try c.out.print("ok {s}\n", .{spec[mem.indexOfScalar(u8, spec, ':').? + 1 ..]});
    } else {
        remote.depth = opts.depth;
        const data = try remote.download(&r, wants.items);
        defer if (data) |src| src.close();
        const pack = if (data) |src| try src.scan(c.gpa, r.pack_cache.bases.limit) else null;
        try t.installDepth(c, &r, pack, &.{}, wants.items, false, "fetch-pack", null, if (opts.depth == 0) null else &remote.cuts);
        if (opts.connectivity) try c.out.writeAll("connectivity-ok\n");
    }
    try c.out.writeByte('\n');
}

// In v2 each request ends with a flush, each response with a response-end.
fn stateless(c: *Ctx, cfg: *const Config, url: Str, service: Str, input: *std.Io.Reader) !bool {
    if (ftp.matches(url)) return false;
    if (!eq(service, "git-upload-pack") or !eq(net.version(c, cfg, false), "version=2")) return false;
    (try endpoint(c, url)).check(c, cfg);
    const session = try @import("net_http.zig").Session.open(c, cfg, url, service, "version=2");
    defer session.client.deinit();
    const ad = session.response.buffered();
    if (ad.len < 4 or !t.starts(ad[4..], "version 2\n")) return false;
    try c.out.writeByte('\n');
    try c.out.writeAll(ad);
    try c.out.flush();
    var buf: [pkt.max]u8 = undefined;
    while (true) {
        const p = pkt.read(input, &buf) catch |e| {
            if (e == error.EndOfStream and session.request.written().len == 0) return true;
            return e;
        };
        const w = &session.request.writer;
        switch (p) {
            .data => |bytes| try pkt.write(w, bytes),
            .delim => try pkt.control(w, .delim),
            .flush => {
                if (session.request.written().len == 0) return true;
                try pkt.control(w, .flush);
                try session.post();
                try c.out.writeAll(session.response.buffered());
                try pkt.control(c.out, .end);
                try c.out.flush();
            },
            else => return error.BadRequest,
        }
    }
}

fn get(c: *Ctx, cfg: *const Config, arg: Str) !void {
    const url = mem.sliceTo(arg, ' ');
    if (url.len == arg.len) return error.BadRequest;
    const data = if (ftp.matches(url)) try ftp.read(c, cfg, url) else try httpRead(c, cfg, url);
    const dest = arg[url.len + 1 ..];
    const file = try std.Io.Dir.cwd().createFile(c.io, dest, .{ .exclusive = true });
    defer file.close(c.io);
    errdefer std.Io.Dir.cwd().deleteFile(c.io, dest) catch {};
    try file.writeStreamingAll(c.io, data);
    try c.out.writeByte('\n');
}
fn httpRead(c: *Ctx, cfg: *const Config, url: Str) !Str {
    (try endpoint(c, url)).check(c, cfg);
    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = c.io };
    defer client.deinit();
    var req = try client.request(.GET, try std.Uri.parse(url), .{ .redirect_behavior = .unhandled });
    defer req.deinit();
    try req.sendBodiless();
    var res = try req.receiveHead(&.{});
    if (res.head.status != .ok) return error.HttpFailure;
    var buf: [8192]u8 = undefined;
    return res.reader(&buf).allocRemaining(c.gpa, .limited(128 * 1024 * 1024));
}

pub fn run(c: *Ctx, args: []const [:0]const u8, input: *std.Io.Reader) !void {
    if (args.len == 0) {
        try c.err.writeAll("error: remote-curl: usage: git remote-curl <remote> [<url>]\n");
        c.exit(1);
    }
    const here = try std.process.currentPathAlloc(c.io, c.gpa);
    const dir = c.env.get("GIT_DIR") orelse @import("repo.zig").discover(c.io, c.gpa, here, c.env.get("GIT_CEILING_DIRECTORIES")) catch null;
    const config = @import("cmd_config.zig");
    const cfg = if (dir) |d| try config.effective(c, d) else try config.read(c, null);
    const url = if (args.len > 1) args[1] else cfg.get(t.fmt(c, "remote.{s}", .{args[0]}), "url") orelse args[0];
    if (mem.indexOf(u8, url, "://") == null) {
        const base = t.fmt(c, "{s}/", .{mem.trimEnd(u8, url, "/")});
        try c.err.print("warning: url has no scheme: {s}\n", .{base});
        c.die("credential url cannot be parsed: {s}", .{base});
    }
    var opts = Options{};
    while (try input.takeDelimiter('\n')) |line| {
        if (line.len == 0) return;
        if (t.starts(line, "list") or t.starts(line, "stateless-connect ")) {
            _ = std.Uri.parse(url) catch |e| {
                if (e == error.InvalidPort and mem.indexOfScalar(u8, url, '@') == null)
                    c.die("unable to access '{s}/': URL rejected: Port number was not a decimal number between 0 and 65535", .{mem.trimEnd(u8, url, "/")});
                return e;
            };
        }
        if (eq(line, "capabilities")) {
            try c.out.writeAll("stateless-connect\nfetch\nget\noption\npush\ncheck-connectivity\nobject-format\n\n");
        } else if (t.starts(line, "option ")) {
            try c.out.writeAll(opts.set(c, line[7..]));
        } else if (eq(line, "list") or eq(line, "list for-push")) {
            try list(c, &cfg, url, !eq(line, "list"), opts);
        } else if (t.starts(line, "stateless-connect ")) {
            if (try stateless(c, &cfg, url, line["stateless-connect ".len..], input)) return;
            try c.out.writeAll("fallback\n");
        } else if (t.starts(line, "fetch ") or t.starts(line, "push ")) {
            try batch(c, &cfg, url, input, line, opts);
        } else if (t.starts(line, "get ")) {
            get(c, &cfg, line[4..]) catch c.die("failed to download file at URL '{s}'", .{mem.sliceTo(line[4..], ' ')});
        } else {
            try c.err.print("error: remote-curl: unknown command '{s}' from git\n", .{line});
            c.exit(1);
        }
        try c.out.flush();
    }
    c.exit(1);
}
