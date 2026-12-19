//! Standalone dumb HTTP plumbing commands: `git http-fetch` and `git http-push`.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const o = @import("object.zig");
const refs = @import("refs.zig");
const t = @import("transport.zig");
const pack = @import("pack.zig");
const pack_index = @import("pack_index.zig");
const pack_write = @import("pack_write.zig");
const http_client = @import("http_client.zig");
const http_dumb = @import("http_dumb.zig");
const Oid = o.Oid;
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = t.eq;
const starts = t.starts;
const fmt = t.fmt;
const hex = t.hex;

pub fn runFetch(c: *Ctx, args: Args) !void {
    fetch(c, args) catch |e| switch (e) {
        error.ObjectNotFound => {
            try c.err.writeAll("error: cannot obtain needed object\n");
            c.exit(255);
        },
        else => return e,
    };
}

fn fetch(c: *Ctx, args: Args) !void {
    const a = c.gpa;
    var commits = false;
    var trees = false;
    var all = false;
    var verbose = false;
    var recover = false;
    var stdin_mode = false;
    var write_ref: ?Str = null;
    var packfile_hash: ?Str = null;
    var pos: std.ArrayList(Str) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-h") or eq(arg, "--help")) {
            try c.err.writeAll("usage: git http-fetch [-c] [-t] [-a] [-v] [--recover] [-w ref] [--stdin | --packfile=hash | commit-id] url\n");
            c.exit(129);
        } else if (eq(arg, "-c")) {
            commits = true;
        } else if (eq(arg, "-t")) {
            trees = true;
        } else if (eq(arg, "-a")) {
            all = true;
        } else if (eq(arg, "-d")) {
            // ignored legacy flag
        } else if (eq(arg, "-v")) {
            verbose = true;
        } else if (eq(arg, "--recover")) {
            recover = true;
        } else if (eq(arg, "--stdin")) {
            stdin_mode = true;
        } else if (starts(arg, "--packfile=")) {
            packfile_hash = arg["--packfile=".len..];
        } else if (starts(arg, "--index-pack-args=")) {
            // accepted for compatibility with git http-fetch --packfile
        } else if (eq(arg, "--index-pack-args")) {
            i += 1;
            if (i >= args.len) return error.Usage;
        } else if (eq(arg, "-w")) {
            i += 1;
            if (i >= args.len) return error.Usage;
            write_ref = args[i];
        } else if (starts(arg, "-w") and arg.len > 2) {
            write_ref = arg[2..];
        } else if (eq(arg, "--")) {
            i += 1;
            while (i < args.len) : (i += 1) try pos.append(a, args[i]);
            break;
        } else if (starts(arg, "-")) {
            return error.Usage;
        } else {
            try pos.append(a, arg);
        }
    }

    if (!commits and !trees and !all) {
        all = true;
    }
    const fetch_commits = all or commits;
    const fetch_trees = all or trees;

    var fail: @import("repo.zig").OpenFailure = .{};
    var repo = try @import("repo.zig").open(c.io, a, c.env, &fail);
    defer repo.deinit();
    const cfg = try @import("cmd_config.zig").read(c, &repo);

    const RefWrite = struct {
        id: Oid,
        ref_suffix: Str,
    };
    var wants: std.ArrayList(Oid) = .empty;
    var ref_writes: std.ArrayList(RefWrite) = .empty;
    var url: Str = "";

    if (packfile_hash != null) {
        if (pos.items.len != 1) return error.Usage;
        url = pos.items[0];
    } else if (stdin_mode) {
        if (pos.items.len != 1) return error.Usage;
        url = pos.items[0];
        var in_buf: [8192]u8 = undefined;
        var stdin_reader = std.Io.File.stdin().readerStreaming(c.io, &in_buf);
        while (try stdin_reader.interface.takeDelimiter('\n')) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            const sep = std.mem.indexOfAny(u8, line, "\t ");
            const id_str = if (sep) |idx| line[0..idx] else line;
            const id = try Oid.parseHex(repo.algo, id_str);
            try wants.append(a, id);
            if (sep) |idx| {
                const ref_col = std.mem.trim(u8, line[idx + 1 ..], " \t");
                if (ref_col.len > 0) {
                    try ref_writes.append(a, .{ .id = id, .ref_suffix = try a.dupe(u8, ref_col) });
                }
            }
        }
    } else {
        if (pos.items.len != 2) return error.Usage;
        const target = pos.items[0];
        url = pos.items[1];
        if (Oid.parseHex(repo.algo, target)) |id| {
            try wants.append(a, id);
        } else |_| {
            // Allow ref name lookup via remote info/refs
            var client = try http_client.HttpClient.init(c, &cfg, url);
            defer client.deinit();
            const base = std.mem.trimEnd(u8, url, "/");
            const res = try client.send("GET", fmt(c, "{s}/info/refs", .{base}), null, &.{}, null, true);
            if (res.status != 200) return error.HttpFailure;
            const disc = try http_dumb.discover(c, &client, base, res.body);
            var matched: ?Oid = null;
            if (eq(target, "HEAD")) {
                matched = disc.head_id;
            } else {
                for (disc.refs.items) |r| {
                    if (eq(r.name, target) or eq(r.name, fmt(c, "refs/{s}", .{target})) or eq(r.name, fmt(c, "refs/heads/{s}", .{target}))) {
                        matched = r.id;
                        break;
                    }
                }
            }
            try wants.append(a, matched orelse return error.InvalidOid);
        }
    }

    var client = try http_client.HttpClient.init(c, &cfg, url);
    defer client.deinit();
    var fetcher = try http_dumb.Fetcher.init(c, &client, url, repo.algo, if (recover) null else &repo);
    fetcher.verbose = verbose;

    if (packfile_hash) |ph| {
        const pack_bytes = try fetcher.fetchRawPackByHash(ph);
        const p = try pack.decode(a, repo.algo, pack_bytes);
        const stem = fmt(c, "objects/pack/pack-{x}", .{p.sum.bytes()});
        const idx_path = fmt(c, "{s}.idx", .{stem});
        if (repo.commonDir().access(c.io, idx_path, .{})) |_| {} else |_| {
            const files = try pack_index.build(a, p, .{});
            const out = [_]pack_write.Output{
                .{ .dir = repo.commonDir(), .path = fmt(c, "{s}.pack", .{stem}), .data = pack_bytes, .exclusive = true },
                .{ .dir = repo.commonDir(), .path = fmt(c, "{s}.rev", .{stem}), .data = files.rev, .exclusive = true },
                .{ .dir = repo.commonDir(), .path = idx_path, .data = files.idx, .exclusive = true },
            };
            try pack_write.publish(a, c.io, &out);
        }
        return;
    }

    try fetcher.walk(wants.items, &.{}, fetch_trees, fetch_commits);

    // Write fetched objects as loose objects into local repository
    for (fetcher.order.items) |id| {
        if (repo.hasObject(&id)) continue;
        const obj = fetcher.objects.get(id).?;
        _ = try repo.writeObject(obj.kind, obj.data);
    }

    if (write_ref) |ref_suffix| {
        if (wants.items.len > 0) {
            try ref_writes.append(a, .{ .id = wants.items[0], .ref_suffix = ref_suffix });
        }
    }
    if (ref_writes.items.len > 0) {
        var updates: std.ArrayList(refs.Update) = .empty;
        for (ref_writes.items) |rw| {
            const full_ref = fmt(c, "refs/{s}", .{rw.ref_suffix});
            try updates.append(a, .{ .name = full_ref, .new = rw.id });
        }
        var tx = try @import("cmd_refs.zig").transaction(c, &repo, "http-fetch", false);
        defer tx.deinit();
        try tx.prepare(updates.items);
        try tx.commit();
    }
}

pub fn runPush(c: *Ctx, args: Args) !void {
    push(c, args) catch |e| switch (e) {
        error.LockFailed => c.exit(1),
        else => return e,
    };
}

fn push(c: *Ctx, args: Args) !void {
    const a = c.gpa;
    var push_all = false;
    var dry_run = false;
    var force = false;
    var verbose = false;
    var pos: std.ArrayList(Str) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-h") or eq(arg, "--help")) {
            try c.err.writeAll("usage: git http-push [--all] [--dry-run] [--force] [--verbose] <remote> [<head>...]\n");
            c.exit(129);
        } else if (eq(arg, "--all")) {
            push_all = true;
        } else if (eq(arg, "--dry-run") or eq(arg, "-n")) {
            dry_run = true;
        } else if (eq(arg, "--force") or eq(arg, "-f")) {
            force = true;
        } else if (eq(arg, "--verbose") or eq(arg, "-v")) {
            verbose = true;
        } else if (eq(arg, "--")) {
            i += 1;
            while (i < args.len) : (i += 1) try pos.append(a, args[i]);
            break;
        } else if (starts(arg, "-")) {
            return error.Usage;
        } else {
            try pos.append(a, arg);
        }
    }

    if (pos.items.len == 0) return error.Usage;
    var fail: @import("repo.zig").OpenFailure = .{};
    var repo = try @import("repo.zig").open(c.io, a, c.env, &fail);
    defer repo.deinit();
    const cfg = try @import("cmd_config.zig").read(c, &repo);

    const remote_arg = pos.items[0];
    const refspecs = pos.items[1..];
    const url = cfg.get(fmt(c, "remote.{s}", .{remote_arg}), "pushurl") orelse
        cfg.get(fmt(c, "remote.{s}", .{remote_arg}), "url") orelse remote_arg;
    const base = std.mem.trimEnd(u8, url, "/");

    var client = try http_client.HttpClient.init(c, &cfg, base);
    defer client.deinit();

    // Probe WebDAV support via PROPFIND (Depth: 0)
    const propfind_hdrs = [_]http_client.Header{.{ .name = "Depth", .value = "0" }};
    const prop_res = try client.send("PROPFIND", fmt(c, "{s}/", .{base}), "text/xml", &propfind_hdrs, "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:propfind xmlns:D=\"DAV:\"><D:prop><D:supportedlock/></D:prop></D:propfind>", true);
    if (prop_res.status != 207 and prop_res.status != 200) {
        return error.WebDavUnsupported;
    }

    // Fetch current remote refs from info/refs
    var remote_refs = std.StringHashMapUnmanaged(Oid).empty;
    var remote_haves: std.ArrayList(Oid) = .empty;
    const info_res = try client.send("GET", fmt(c, "{s}/info/refs", .{base}), null, &.{}, null, true);
    if (info_res.status == 200) {
        const disc = try http_dumb.discover(c, &client, base, info_res.body);
        for (disc.refs.items) |r| {
            try remote_refs.put(a, r.name, r.id);
            try remote_haves.append(a, r.id);
        }
    } else if (info_res.status != 404) {
        return error.HttpFailure;
    }

    // Build list of ref updates
    var store: refs.Store = .{ .repo = &repo };
    const local_refs = try store.list();
    const PushSpec = struct {
        dst: Str,
        new_id: ?Oid, // null = delete
        forced: bool,
    };
    var specs: std.ArrayList(PushSpec) = .empty;

    if (push_all) {
        for (local_refs) |lr| {
            if (!starts(lr.name, "refs/heads/")) continue;
            if (lr.value.oid) |oid| {
                try specs.append(a, .{ .dst = lr.name, .new_id = oid, .forced = force });
            }
        }
    } else if (refspecs.len == 0) {
        // Matching refs
        for (local_refs) |lr| {
            if (!starts(lr.name, "refs/heads/")) continue;
            if (remote_refs.contains(lr.name)) {
                if (lr.value.oid) |oid| {
                    try specs.append(a, .{ .dst = lr.name, .new_id = oid, .forced = force });
                }
            }
        }
    } else {
        for (refspecs) |raw_spec| {
            var spec = raw_spec;
            var spec_force = force;
            if (starts(spec, "+")) {
                spec_force = true;
                spec = spec[1..];
            }
            if (std.mem.indexOfScalar(u8, spec, ':')) |colon| {
                const src = spec[0..colon];
                const dst_raw = spec[colon + 1 ..];
                const dst = normalizeRefName(c, dst_raw);
                if (src.len == 0) {
                    try specs.append(a, .{ .dst = dst, .new_id = null, .forced = spec_force });
                } else {
                    const oid = try resolveLocalRef(&store, src);
                    try specs.append(a, .{ .dst = dst, .new_id = oid, .forced = spec_force });
                }
            } else {
                const full = normalizeRefName(c, spec);
                const oid = try resolveLocalRef(&store, spec);
                try specs.append(a, .{ .dst = full, .new_id = oid, .forced = spec_force });
            }
        }
    }

    // Validate fast-forward and collect objects to upload
    var want_upload: std.ArrayList(Oid) = .empty;
    for (specs.items) |sp| {
        const new_id = sp.new_id orelse continue;
        if (remote_refs.get(sp.dst)) |old_id| {
            if (old_id.eql(new_id)) continue;
            if (!sp.forced) {
                if (!repo.hasObject(&old_id)) return error.NonFastForward;
                var g: t.Graph = .{ .repo = &repo };
                if (!try g.ancestor(old_id, new_id)) return error.NonFastForward;
            }
        }
        try want_upload.append(a, new_id);
    }

    // Walk local objects needed by remote
    var graph: t.Graph = .{ .repo = &repo };
    for (remote_haves.items) |hid| {
        if (repo.hasObject(&hid)) {
            graph.walk(&.{hid}, false, null) catch {};
        }
    }
    var to_upload: std.ArrayList(Oid) = .empty;
    if (want_upload.items.len > 0) {
        try graph.walk(want_upload.items, false, &to_upload);
    }

    if (dry_run) {
        if (verbose) {
            try c.err.print("Would push {d} object(s) and {d} ref(s)\n", .{ to_upload.items.len, specs.items.len });
        }
        return;
    }

    // Lock info/refs and the affected branches before publishing any
    // objects. Release previously acquired locks even if a later LOCK fails.
    const info_url = fmt(c, "{s}/info/refs", .{base});
    var locks: std.ArrayList(Lock) = .empty;
    defer for (locks.items) |lock| unlockRef(c, &client, lock.url, lock.token);
    try locks.ensureTotalCapacity(a, specs.items.len + 1);
    try ensureRemoteDirs(c, &client, base, "info/refs");
    locks.appendAssumeCapacity(try acquireLock(c, &client, info_url, "info/refs"));
    for (specs.items, 0..) |sp, spec_index| {
        if (sp.new_id) |new_id| {
            if (remote_refs.get(sp.dst)) |old_id| {
                if (old_id.eql(new_id)) continue;
            }
        }
        try ensureRemoteDirs(c, &client, base, sp.dst);
        const url_ref = fmt(c, "{s}/{s}", .{ base, sp.dst });
        var lock = try acquireLock(c, &client, url_ref, sp.dst);
        lock.spec_index = spec_index;
        locks.appendAssumeCapacity(lock);
    }

    // Upload missing loose objects via MKCOL + PUT
    var created_dirs = std.StringHashMapUnmanaged(void).empty;
    for (to_upload.items) |id| {
        const h = hex(c, id);
        const dir_prefix = h[0..2];
        const obj_url = fmt(c, "{s}/objects/{s}/{s}", .{ base, dir_prefix, h[2..] });
        const head_res = try client.send("HEAD", obj_url, null, &.{}, null, true);
        if (head_res.status == 200) continue;

        if (!created_dirs.contains(dir_prefix)) {
            _ = client.send("MKCOL", fmt(c, "{s}/objects/{s}/", .{ base, dir_prefix }), null, &.{}, null, true) catch {};
            try created_dirs.put(a, dir_prefix, {});
        }
        const obj = try repo.readObject(&id);
        defer obj.deinit(repo.gpa);
        const compressed = try o.deflate(a, obj.kind, obj.data);
        const put_res = try client.send("PUT", obj_url, "application/octet-stream", &.{}, compressed, true);
        if (put_res.status < 200 or put_res.status >= 300) return error.HttpFailure;
    }

    for (locks.items[1..]) |lock| {
        const sp = specs.items[lock.spec_index];
        const hdrs = [_]http_client.Header{lock.condition(c)};
        if (sp.new_id) |new_id| {
            const ref_body = fmt(c, "{s}\n", .{hex(c, new_id)});
            const put_res = try client.send("PUT", lock.url, "text/plain", &hdrs, ref_body, true);
            if (put_res.status < 200 or put_res.status >= 300) return error.HttpFailure;
            try remote_refs.put(a, sp.dst, new_id);
        } else {
            const del_res = try client.send("DELETE", lock.url, null, &hdrs, null, true);
            if (del_res.status != 404 and (del_res.status < 200 or del_res.status >= 300)) return error.HttpFailure;
            _ = remote_refs.remove(sp.dst);
        }
    }

    // Update remote info/refs so dumb HTTP readers see the new refs
    if (locks.items.len > 1) {
        var names: std.ArrayList(Str) = .empty;
        var it = remote_refs.keyIterator();
        while (it.next()) |k| try names.append(a, k.*);
        std.mem.sort(Str, names.items, {}, struct {
            fn less(_: void, x: Str, y: Str) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        var info_buf: std.Io.Writer.Allocating = .init(a);
        for (names.items) |name| {
            const id = remote_refs.get(name).?;
            try info_buf.writer.print("{s}\t{s}\n", .{ hex(c, id), name });
            if (starts(name, "refs/tags/") and repo.hasObject(&id)) {
                if (refs.peel(&repo, id, null)) |peeled| {
                    if (!peeled.eql(id)) {
                        try info_buf.writer.print("{s}\t{s}^{{}}\n", .{ hex(c, peeled), name });
                    }
                } else |_| {}
            }
        }
        const hdrs = [_]http_client.Header{locks.items[0].condition(c)};
        const put_res = try client.send("PUT", info_url, "text/plain", &hdrs, info_buf.written(), true);
        if (put_res.status < 200 or put_res.status >= 300) return error.HttpFailure;
    }
}

fn normalizeRefName(c: *Ctx, name: Str) Str {
    if (starts(name, "refs/")) return name;
    return fmt(c, "refs/heads/{s}", .{name});
}

fn resolveLocalRef(store: *refs.Store, name: Str) !Oid {
    if (store.follow(name)) |r| {
        if (r.value.oid) |oid| return oid;
    } else |_| {}
    if (!starts(name, "refs/")) {
        for ([_]Str{ "refs/heads/", "refs/tags/" }) |prefix| {
            const full = std.fmt.allocPrint(store.repo.gpa, "{s}{s}", .{ prefix, name }) catch return error.OutOfMemory;
            if (store.follow(full)) |r| {
                if (r.value.oid) |oid| return oid;
            } else |_| {}
        }
    }
    return try Oid.parseHex(store.repo.algo, name);
}

fn ensureRemoteDirs(c: *Ctx, client: *http_client.HttpClient, base: Str, rel_path: Str) !void {
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, rel_path, pos, '/')) |slash| {
        const dir_path = rel_path[0..slash];
        _ = client.send("MKCOL", fmt(c, "{s}/{s}/", .{ base, dir_path }), null, &.{}, null, true) catch {};
        pos = slash + 1;
    }
}

const Lock = struct {
    url: Str,
    token: Str,
    spec_index: usize = 0,

    fn condition(self: Lock, c: *Ctx) http_client.Header {
        return .{ .name = "If", .value = fmt(c, "(<{s}>)", .{self.token}) };
    }
};

fn acquireLock(c: *Ctx, client: *http_client.HttpClient, url: Str, name: Str) !Lock {
    const hdrs = [_]http_client.Header{.{ .name = "Timeout", .value = "Second-600" }};
    const body = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:lockinfo xmlns:D=\"DAV:\"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>";
    const res = try client.send("LOCK", url, "text/xml", &hdrs, body, true);
    if (res.status >= 200 and res.status < 300) {
        if (lockToken(res)) |token| {
            if (token.len > 0 and std.mem.indexOfAny(u8, token, "\r\n<>") == null)
                return .{ .url = url, .token = token };
        }
    }
    try c.err.print("error: cannot lock {s} (HTTP {d})\n", .{ name, res.status });
    return error.LockFailed;
}

fn lockToken(res: http_client.Response) ?Str {
    if (res.getHeader("Lock-Token")) |lt| {
        return std.mem.trim(u8, lt, " \t<>");
    }
    // Extract opaquelocktoken from XML response body
    if (std.mem.indexOf(u8, res.body, "opaquelocktoken:")) |start| {
        const rest = res.body[start..];
        const end = std.mem.indexOfAny(u8, rest, "< \t\r\n\"") orelse rest.len;
        return rest[0..end];
    }
    return null;
}

fn unlockRef(c: *Ctx, client: *http_client.HttpClient, url: Str, token: Str) void {
    const hdrs = [_]http_client.Header{.{ .name = "Lock-Token", .value = fmt(c, "<{s}>", .{token}) }};
    _ = client.send("UNLOCK", url, null, &hdrs, null, true) catch {};
}
