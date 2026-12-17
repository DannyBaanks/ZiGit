//! send-pack and fetch-pack use the same connection, negotiation and
//! publication code as push/fetch, without tracking refs or FETCH_HEAD.
const std = @import("std");
const t = @import("transport.zig");
const net = @import("net.zig");
const transport = @import("cmd_transport.zig");
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;
const Str = []const u8;
const eq = t.eq;
const starts = t.starts;

fn diag(c: *Ctx, url: Str, ep: net.Endpoint) !void {
    try c.out.print("Diag: url={s}\nDiag: protocol={s}\n", .{ url, ep.scheme });
    var path = ep.path;
    if (eq(ep.scheme, "ssh")) {
        try c.out.print("Diag: userandhost={s}\nDiag: port={s}\n", .{ ep.host, ep.port orelse "NONE" });
    } else {
        var host: Str = "";
        if (std.mem.indexOf(u8, url, "://")) |i| {
            const rest = url[i + 3 ..];
            host = std.mem.sliceTo(rest, '/');
            if (eq(ep.scheme, "file")) path = std.Uri.percentDecodeInPlace(try c.gpa.dupe(u8, rest[host.len..]));
        }
        try c.out.print("Diag: hostandport={s}\n", .{host});
    }
    try c.out.print("Diag: path={s}\n", .{path});
}

pub fn run(c: *Ctx, push: bool, args: []const [:0]const u8) !void {
    var opt: transport.Options = .{ .plumbing = true };
    var depth: u31 = 0;
    var keep = false;
    var filter = false;
    var stdin = false;
    var diagnose = false;
    var flags = true;
    var url: ?Str = null;
    var names: std.ArrayList(Str) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!flags or !starts(arg, "-")) {
            if (url == null) url = arg else try names.append(c.gpa, arg);
            if (!push) flags = false;
            continue;
        }
        const key = std.mem.sliceTo(arg, '=');
        if (!push and starts(arg, "--depth=")) {
            depth = try std.fmt.parseInt(u31, arg[8..], 10);
            if (depth == 0) return error.InvalidDepth;
            continue;
        }
        if (eq(arg, "--")) flags = false else if (eq(arg, "--stdin")) stdin = true else if (eq(arg, "--all")) opt.all = true else if (push and eq(arg, "--atomic")) opt.atomic = true else if (push and (eq(arg, "--force") or eq(arg, "-f"))) opt.force = true else if (push and (eq(arg, "--dry-run") or eq(arg, "-n"))) opt.dry_run = true else if (!push and eq(arg, "--diag-url")) diagnose = true else if (eq(key, "--exec") or eq(key, if (push) "--receive-pack" else "--upload-pack")) {
            opt.program = if (key.len < arg.len) arg[key.len + 1 ..] else blk: {
                i += 1;
                if (i == args.len) return error.Usage;
                break :blk args[i];
            };
        } else if (!push and (eq(arg, "--keep") or eq(arg, "-k"))) keep = true else if (!push and starts(arg, "--filter=")) filter = true else if (eq(arg, "-q") or eq(arg, "-v") or eq(arg, "--quiet") or eq(arg, "--verbose") or eq(arg, "--no-progress") or eq(arg, "--thin")) {
            // Always keep a self-contained pack. No progress meter.
        } else return error.Usage;
    }
    const target = url orelse return error.Usage;
    const ep = try net.Endpoint.parse(c, target);
    var repo = c.openRepo();
    defer repo.deinit();
    if (diagnose) return diag(c, target, ep);
    if (stdin) {
        var iter = std.mem.tokenizeScalar(u8, c.readStdin(), '\n');
        while (iter.next()) |line| try names.append(c.gpa, line);
    }
    if (push and opt.all and names.items.len != 0) return error.Usage;
    const cfg = try @import("cmd_config.zig").read(c, &repo);
    if (eq(ep.scheme, "file") and eq(opt.program orelse "", if (push) "git-receive-pack" else "git-upload-pack")) opt.program = null;
    var remote = try transport.Remote.start(c, &cfg, ep, opt, if (push) "push" else "fetch-pack");
    defer if (remote.bundle) |b| b.close(c) else remote.conn.close();
    if (remote.algo != repo.algo) return error.ObjectFormatMismatch;
    if (push) return transport.send(c, &remote, &repo, opt, names.items, target, null, "");
    remote.depth = depth;
    if (filter) try c.err.writeAll("warning: filtering not recognized by server, ignoring\n");
    return fetch(c, &repo, &remote, names.items, opt.all, keep);
}

fn fetch(c: *Ctx, repo: *Repo, remote: *transport.Remote, names: []const Str, all: bool, keep: bool) !void {
    var wanted: std.StringHashMapUnmanaged(bool) = .empty;
    for (names) |name| try wanted.put(c.gpa, name, false);
    var selected: std.ArrayList(transport.RemoteRef) = .empty;
    var ids: std.ArrayList(Oid) = .empty;
    for (remote.list.items) |ref| {
        if (wanted.getPtr(ref.name)) |found| found.* = true else if (!all or (remote.depth != 0 and starts(ref.name, "refs/tags/"))) continue;
        try selected.append(c.gpa, ref);
        try ids.append(c.gpa, ref.id);
    }
    var failed = false;
    for (names) |name| {
        const found = wanted.getPtr(name).?;
        if (found.*) continue;
        found.* = true;
        if (Oid.parseHex(remote.algo, name)) |id| {
            for (remote.list.items) |ref| {
                if (ref.id.eql(id) or (ref.peeled != null and ref.peeled.?.eql(id))) break;
            } else {
                try c.err.print("error: Server does not allow request for unadvertised object {s}\n", .{name});
                failed = true;
                continue;
            }
            try selected.append(c.gpa, .{ .id = id, .name = name });
            try ids.append(c.gpa, id);
        } else |_| {
            try c.err.print("error: no such remote ref {s}\n", .{name});
            failed = true;
        }
    }
    const data = try remote.download(repo, ids.items);
    defer if (data) |src| src.close();
    if (selected.items.len == 0) return error.Rejected;
    const pack = if (data) |src| try src.scan(c.gpa, repo.pack_cache.bases.limit) else null;
    try t.installDepth(c, repo, pack, &.{}, ids.items, false, "fetch-pack", null, if (remote.depth == 0) null else &remote.cuts);
    if (keep) if (pack) |incoming| {
        const path = t.fmt(c, "objects/pack/pack-{x}.keep", .{incoming.sum.bytes()});
        @import("pack_write.zig").publish(c.gpa, c.io, &.{.{ .dir = repo.commonDir(), .path = path, .exclusive = true, .data = "fetch-pack\n" }}) catch |e| if (e != error.PathAlreadyExists) return e;
        try c.out.print("keep\t{x}\n", .{incoming.sum.bytes()});
    };
    for (selected.items) |ref| try c.out.print("{x} {s}\n", .{ ref.id.bytes(), ref.name });
    if (failed) return error.Rejected;
}
