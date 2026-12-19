const shallow = @import("wire_depth.zig");
const net = @import("net.zig");
const stream = @import("pack_stream.zig");
const std = @import("std");
const t = @import("transport.zig");
const pkt = @import("pktline.zig");
const refs = @import("refs.zig");
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = t.eq;
const starts = t.starts;
const fmt = t.fmt;
const hex = t.hex;
const Ids = std.ArrayList(Oid);
const Updates = std.ArrayList(refs.Update);
pub fn handles(cmd: Str) bool {
    for ([_]Str{ "upload-pack", "receive-pack", "clone", "fetch", "push", "ls-remote" }) |name| if (eq(cmd, name)) return true;
    return false;
}
pub fn run(c: *Ctx, cmd: Str, args: Args) void {
    if (!eq(cmd, "upload-pack") and !eq(cmd, "receive-pack")) {
        client(c, cmd, args) catch |e| switch (e) {
            error.Rejected => c.exit(1),
            error.Reported => c.exit(128),
            error.NoMatch => c.exit(2),
            error.RemoteError => c.exit(128),
            else => c.die("{s}: {t}", .{ cmd, e }),
        };
        return;
    }
    serve(c, eq(cmd, "receive-pack"), args) catch |e| c.die("{s}: {t}", .{ cmd, e });
}
fn flush(w: *std.Io.Writer) !void {
    try pkt.control(w, .flush);
    try w.flush();
}
fn has(caps: Str, word: Str) bool {
    var it = std.mem.tokenizeAny(u8, caps, " \n");
    while (it.next()) |v| if (eq(v, word)) return true;
    return false;
}
fn hidden(cfg: *const Config, name: Str, push: bool) bool {
    var hide = false;
    for (cfg.entries.items) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.key, "hiderefs")) continue;
        if (!std.ascii.eqlIgnoreCase(entry.section, "transfer") and !std.ascii.eqlIgnoreCase(entry.section, if (push) "receive" else "uploadpack")) continue;
        const negative = starts(entry.value, "!");
        var prefix = std.mem.trimEnd(u8, entry.value[@intFromBool(negative)..], "/");
        if (starts(prefix, "^")) prefix = prefix[1..];
        if (starts(name, prefix) and (name.len == prefix.len or name[prefix.len] == '/')) hide = !negative;
    }
    return hide;
}
fn advertise(c: *Ctx, s: *refs.Store, push: bool, v2: bool, opts: []const Str) !void {
    const w = c.out;
    const cfg = try refs.readConfig(s.repo);
    const head = try s.follow("HEAD");
    const sym = if (eq(head.name, "HEAD")) "" else fmt(c, " symref=HEAD:{s}", .{head.name});
    const caps = fmt(c, "\x00{s} object-format={s}", .{ if (push) @as(Str, "report-status atomic delete-refs no-thin ofs-delta") else fmt(c, "multi_ack_detailed shallow side-band-64k ofs-delta no-progress{s}", .{sym}), @tagName(s.repo.algo) });
    var first = true;
    var peel = !v2;
    var symrefs = false;
    var unborn = false;
    for (opts) |o| {
        if (eq(o, "peel")) peel = true;
        if (eq(o, "symrefs")) symrefs = true;
        if (eq(o, "unborn")) unborn = true;
    }
    var all: std.ArrayList(refs.Ref) = .empty;
    if (!push) try all.append(c.gpa, .{ .name = "HEAD", .value = .{ .oid = head.value.oid, .target = if (sym.len != 0) head.name else null } });
    try all.appendSlice(c.gpa, try s.list());
    for (all.items) |ref| {
        if (hidden(&cfg, ref.name, push)) continue;
        var match = true;
        for (opts) |o| if (starts(o, "ref-prefix ")) {
            match = starts(ref.name, o[11..]);
            if (match) break;
        };
        if (!match) continue;
        const id = ref.value.oid;
        if (id == null and !(unborn and ref.value.target != null)) continue;
        const name = ref.name;
        const target = if (symrefs and ref.value.target != null) fmt(c, " symref-target:{s}", .{ref.value.target.?}) else "";
        var peeled: Str = "";
        if (peel and id != null and starts(name, "refs/tags/")) {
            const dest = try refs.peel(s.repo, id.?, null);
            if (!dest.eql(id.?)) peeled = hex(c, dest);
        }
        const attr = if (v2 and peeled.len > 0) fmt(c, " peeled:{s}", .{peeled}) else "";
        try pkt.write(w, fmt(c, "{s} {s}{s}{s}{s}\n", .{ if (id) |oid| hex(c, oid) else "unborn", name, if (first and !v2) caps else "", target, attr }));
        first = false;
        if (!v2 and peeled.len > 0) try pkt.write(w, fmt(c, "{s} {s}^{{}}\n", .{ peeled, name }));
    }
    if (first and !v2) try pkt.write(w, fmt(c, "{s} capabilities^{{}}{s}\n", .{ hex(c, .{ .algo = s.repo.algo }), caps }));
    try flush(w);
}
const Input = struct {
    c: *Ctx,
    r: *std.Io.Reader,
    buf: [pkt.max]u8 = undefined,
    fn next(in: *Input) !?Str {
        const p = try pkt.read(in.r, &in.buf);
        switch (p) {
            .flush => return null,
            .delim => return error.Delimiter,
            .data => |data| {
                return std.mem.trimEnd(u8, try in.c.gpa.dupe(u8, data), "\n");
            },
            .failure => |msg| {
                try in.c.err.print("fatal: remote error: {s}\n", .{std.mem.trimEnd(u8, msg, "\n")});
                return error.RemoteError;
            },
            else => return error.BadPacket,
        }
    }
};
fn upload(c: *Ctx, in: *Input, s: *refs.Store, v2: bool) !void {
    const r = s.repo;
    const w = c.out;
    var wants: Ids = .empty;
    var haves: Ids = .empty;
    var caps: Str = "";
    var depth: u31 = 0;
    var done = false;
    var tips = std.AutoHashMapUnmanaged(Oid, void).empty;
    const cfg = try refs.readConfig(r);
    for (try s.list()) |ref| if (!hidden(&cfg, ref.name, false)) if (ref.value.oid) |id| try tips.put(c.gpa, id, {});
    if (!hidden(&cfg, "HEAD", false)) if ((try s.follow("HEAD")).value.oid) |id| try tips.put(c.gpa, id, {});
    while (try in.next()) |line| {
        if (starts(line, "want ")) {
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            _ = it.next();
            const id = try Oid.parseHex(r.algo, it.next() orelse return error.InvalidOid);
            if (!tips.contains(id)) {
                try pkt.write(w, fmt(c, "ERR upload-pack: not our ref {s}", .{hex(c, id)}));
                return error.UnknownWant;
            }
            if (wants.items.len == 0) caps = it.rest();
            try wants.append(c.gpa, id);
        } else if (starts(line, "have ")) {
            const id = try Oid.parseHex(r.algo, line[5..]);
            if (r.hasObject(&id)) try haves.append(c.gpa, id);
        } else if (starts(line, "deepen ")) {
            depth = try std.fmt.parseInt(u31, line[7..], 10);
            if (depth == 0) return error.InvalidDepth;
        } else if (eq(line, "done")) done = true;
    }
    if (wants.items.len == 0) return;
    const cuts = try shallow.boundary(r, wants.items, depth);
    if (v2) {
        if (!done) {
            try pkt.write(w, "acknowledgments\n");
            if (haves.items.len == 0) {
                try pkt.write(w, "NAK\n");
                return flush(w);
            }
            for (haves.items) |id| try pkt.write(w, fmt(c, "ACK {s}\n", .{hex(c, id)}));
            try pkt.write(w, "ready\n");
            try pkt.control(w, .delim);
        }
        if (depth != 0) try shallow.advertise(c, &cuts, true);
        try pkt.write(w, "packfile\n");
    } else {
        if (depth != 0) try shallow.advertise(c, &cuts, false);
        while (true) {
            const line = try in.next() orelse {
                try pkt.write(w, "NAK\n");
                try w.flush();
                continue;
            };
            if (eq(line, "done")) break;
            if (!starts(line, "have ")) return error.BadRequest;
            const id = try Oid.parseHex(r.algo, line[5..]);
            if (r.hasObject(&id)) {
                try haves.append(c.gpa, id);
                if (has(caps, "multi_ack_detailed")) try pkt.write(w, fmt(c, "ACK {s} common\n", .{hex(c, id)}));
            }
        }
        try pkt.write(w, if (haves.getLastOrNull()) |last| fmt(c, "ACK {s}\n", .{hex(c, last)}) else "NAK\n");
    }
    var buf: [65536]u8 = undefined;
    var side = stream.Sideband.init(w, &buf);
    const dest = if (v2 or has(caps, "side-band-64k")) &side.writer else w;
    try t.encodeDepth(r, wants.items, haves.items, v2 or has(caps, "ofs-delta"), dest, &cuts);
    if (dest == w) return;
    try dest.flush();
    try flush(w);
}
fn receive(c: *Ctx, in: *Input, s: *refs.Store) !void {
    const r = s.repo;
    const cfg = try refs.readConfig(r);
    const head = try s.follow("HEAD");
    const zero: Oid = .{ .algo = r.algo };
    var list: Updates = .empty;
    var report = false;
    var needs_pack = false;
    var reason: ?Str = null;
    while (try in.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, 0);
        var words = std.mem.splitScalar(u8, parts.next().?, ' ');
        if (list.items.len == 0) report = has(parts.next() orelse "", "report-status");
        const old = try Oid.parseHex(r.algo, words.next().?);
        const new = try Oid.parseHex(r.algo, words.next() orelse return error.BadRequest);
        const name = words.rest();
        if (!starts(name, "refs/") or !refs.valid(name, false, false)) return error.BadRef;
        if (hidden(&cfg, name, true)) reason = if (new.eql(zero)) "deny deleting a hidden ref" else "deny updating a hidden ref";
        if (!new.eql(zero)) needs_pack = true;
        if (!refs.boolean(cfg.get("core", "bare"), false) and eq(name, head.name)) {
            const mode = cfg.get("receive", if (new.eql(zero)) "denyDeleteCurrent" else "denyCurrentBranch") orelse "refuse";
            if ((!has("ignore warn false no off 0", mode) or mode.len == 0) and (new.eql(zero) or !std.ascii.eqlIgnoreCase(mode, "updateInstead"))) reason = if (new.eql(zero)) "deletion of the current branch prohibited" else "branch is currently checked out";
        }
        if (new.eql(zero) and refs.boolean(cfg.get("receive", "denyDeletes"), false)) reason = "deletion prohibited";
        try list.append(c.gpa, .{ .name = name, .old = old, .new = new, .no_deref = true });
    }
    if (list.items.len == 0) return;
    const data = if (needs_pack) try stream.Source.spool(c.io, r.commonDir(), r.algo) else null;
    defer if (data) |src| src.close();
    if (data) |src| try src.receive(in.r);
    var unpack: Str = "ok";
    if (reason == null) t.install(c, r, data, list.items, &.{}, refs.boolean(cfg.get("receive", "denyNonFastForwards"), false), "push", null) catch |e| {
        reason = switch (e) {
            error.PreReceive => "pre-receive hook declined",
            error.UpdateHook => "hook declined",
            error.NonFastForward => "non-fast-forward",
            error.RefFailure => "failed to update ref",
            else => blk: {
                unpack = @errorName(e);
                break :blk "unpacker error";
            },
        };
    };
    if (report) {
        try pkt.write(c.out, fmt(c, "unpack {s}\n", .{unpack}));
        for (list.items) |u| try pkt.write(c.out, if (reason) |why| fmt(c, "ng {s} {s}\n", .{ u.name, why }) else fmt(c, "ok {s}\n", .{u.name}));
        try flush(c.out);
    } else if (reason != null) return error.Rejected;
}
fn serve(c: *Ctx, push: bool, args: Args) !void {
    var path: ?Str = null;
    var only = false;
    var rpc = false;
    for (args) |arg| {
        if (eq(arg, "--advertise-refs") or eq(arg, "--http-backend-info-refs")) only = true else if (eq(arg, "--stateless-rpc")) rpc = true else if (eq(arg, "--strict") or eq(arg, "--")) continue else if (path == null) path = arg else return error.Usage;
    }
    const dir = path orelse return error.Usage;
    // Like git's enter_repo: the path itself, its `.git` directory, or the
    // `gitdir:` file a linked worktree or submodule keeps there.
    const dotgit = fmt(c, "{s}/.git", .{dir});
    var repo = t.open(c, dir) catch t.open(c, dotgit) catch blk: {
        const base = try fs_path.resolve(c.gpa, &.{ try std.process.currentPathAlloc(c.io, c.gpa), dir });
        const target = try @import("repo.zig").readGitfile(c.io, c.gpa, base, dotgit) orelse return error.NotARepository;
        break :blk try t.open(c, target);
    };
    var buf: [8192]u8 = undefined;
    var file = std.Io.File.stdin().readerStreaming(c.io, &buf);
    return serveRepo(c, &repo, &file.interface, push, c.env.get("GIT_PROTOCOL") orelse "", rpc, only);
}

pub fn serveRepo(c: *Ctx, repo: *Repo, reader: *std.Io.Reader, push: bool, protocol: Str, rpc: bool, only: bool) !void {
    var s: refs.Store = .{ .repo = repo };
    const v2 = !push and starts(protocol, "version=2");
    var in: Input = .{ .c = c, .r = reader };
    if (!rpc or only) {
        if (v2) {
            try pkt.write(c.out, "version 2\n");
            const cfg = try refs.readConfig(repo);
            try pkt.write(c.out, if (eq(cfg.get("lsrefs", "unborn") orelse "advertise", "advertise")) "ls-refs=unborn\n" else "ls-refs\n");
            try pkt.write(c.out, "fetch=shallow\n");
            try pkt.write(c.out, fmt(c, "object-format={s}\n", .{@tagName(repo.algo)}));
            try flush(c.out);
        } else {
            if (starts(protocol, "version=1")) try pkt.write(c.out, "version 1\n");
            try advertise(c, &s, push, false, &.{});
        }
    }
    if (only) return;
    if (push) return receive(c, &in, &s);
    if (!v2) return upload(c, &in, &s, false);
    while (true) {
        const command = (in.next() catch |e| if (e == error.EndOfStream) return else return e) orelse return;
        var delim = false;
        while (true) {
            _ = (in.next() catch |e| if (e == error.Delimiter) {
                delim = true;
                break;
            } else return e) orelse break;
        }
        if (eq(command, "command=ls-refs")) {
            var opts: std.ArrayList(Str) = .empty;
            if (delim) while (try in.next()) |line| {
                try opts.append(c.gpa, line);
            };
            try advertise(c, &s, false, true, opts.items);
        } else if (eq(command, "command=fetch") and delim) try upload(c, &in, &s, true) else return error.BadCommand;
        if (rpc) return;
    }
}

const object = @import("object.zig");
const fs_path = std.fs.path;
const Config = @import("config.zig").Config;
pub const Options = struct {
    plumbing: bool = false,
    dry_run: bool = false,
    verify: bool = true,
    verbose: bool = false,
    family: ?Str = null,
    program: ?Str = null,
    branch: ?Str = null,
    quiet: bool = false,
    bare: bool = false,
    no_checkout: bool = false,
    force: bool = false,
    delete: bool = false,
    tags: bool = false,
    no_tags: bool = false,
    prune: bool = false,
    heads: bool = false,
    refs_only: bool = false,
    symref: bool = false,
    exit_code: bool = false,
    url_only: bool = false,
    atomic: bool = false,
    single: bool = false,
    no_single: bool = false,
    depth: u31 = 0,
    shallow_submodules: ?bool = null,
    all: bool = false,
    fetch_recurse: ?Str = null,
    push_recurse: ?Str = null,
    no_fetch_head: bool = false,
    recurse: std.ArrayList(Str) = .empty,
    positional: std.ArrayList(Str) = .empty,
    fn parse(c: *Ctx, cmd: Str, args: Args) !Options {
        var opt: Options = .{};
        var i: usize = 0;
        var flags = true;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (!flags or !starts(arg, "-")) {
                try opt.positional.append(c.gpa, arg);
                continue;
            }
            if (eq(arg, "--")) {
                flags = false;
                continue;
            }
            if (!eq(cmd, "ls-remote") and (eq(arg, "-4") or eq(arg, "-6") or eq(arg, "--ipv4") or eq(arg, "--ipv6"))) {
                opt.family = if (arg[arg.len - 1] == '4') "-4" else "-6";
                continue;
            }
            if (eq(cmd, "push") and (eq(arg, "--verify") or eq(arg, "--no-verify"))) {
                opt.verify = eq(arg, "--verify");
                continue;
            }
            if (eq(cmd, "clone") and eq(arg, "--no-local")) continue;
            if (eq(cmd, "clone") and eq(arg, "--no-single-branch")) {
                opt.no_single = true;
                opt.single = false;
                continue;
            }
            if (eq(cmd, "clone") and (eq(arg, "--shallow-submodules") or eq(arg, "--no-shallow-submodules"))) {
                opt.shallow_submodules = eq(arg, "--shallow-submodules");
                continue;
            }
            if ((eq(cmd, "clone") or eq(cmd, "fetch")) and (eq(arg, "--depth") or starts(arg, "--depth="))) {
                const raw = if (starts(arg, "--depth=")) arg[8..] else blk: {
                    i += 1;
                    if (i >= args.len) return error.MissingArgument;
                    break :blk args[i];
                };
                const d = std.fmt.parseInt(u31, raw, 10) catch return error.InvalidDepth;
                if (d == 0) return error.InvalidDepth;
                opt.depth = d;
                continue;
            }
            if (eq(arg, "-v") or eq(arg, "--verbose")) {
                opt.verbose = true;
                continue;
            }
            const key_name = std.mem.sliceTo(arg, '=');
            if (eq(cmd, "push") and (eq(key_name, "--recurse-submodules") or eq(arg, "--no-recurse-submodules"))) {
                opt.push_recurse = if (eq(arg, "--no-recurse-submodules")) "no" else if (arg.len > key_name.len) arg[key_name.len + 1 ..] else "on-demand";
                continue;
            }
            if (eq(cmd, "fetch")) {
                if (eq(key_name, "--recurse-submodules") or eq(arg, "--no-recurse-submodules")) {
                    opt.fetch_recurse = if (eq(arg, "--no-recurse-submodules")) "false" else if (arg.len > key_name.len) arg[key_name.len + 1 ..] else "true";
                    if (!eq(opt.fetch_recurse.?, "on-demand") and @import("config.zig").boolWord(opt.fetch_recurse.?) == null) return error.UnsupportedOption;
                    continue;
                }
                if (eq(arg, "--no-write-fetch-head")) {
                    opt.no_fetch_head = true;
                    continue;
                }
            }
            if (eq(cmd, "clone") and (eq(key_name, "--recurse-submodules") or eq(key_name, "--recursive"))) {
                try opt.recurse.append(c.gpa, if (arg.len > key_name.len) arg[key_name.len + 1 ..] else ".");
                continue;
            }
            const allowed: Str = if (eq(cmd, "push")) "-f --force -d --delete --tags --all --atomic --receive-pack --exec" else if (eq(cmd, "clone")) "--bare -n --no-checkout --no-tags --single-branch -b --branch -u --upload-pack" else if (eq(cmd, "fetch")) "-f --force -p --prune -t --tags --no-tags --atomic --upload-pack" else "-h --heads -t --tags --symref --refs --exit-code --get-url --upload-pack";
            if (!has(allowed, key_name) and !eq(arg, "-q") and !eq(arg, "--quiet")) return error.UnsupportedOption;
            const pairs = [_]struct { Str, Str, *bool }{
                .{ "-q", "--quiet", &opt.quiet },    .{ "", "--bare", &opt.bare },       .{ "-n", "--no-checkout", &opt.no_checkout },
                .{ "-f", "--force", &opt.force },    .{ "-d", "--delete", &opt.delete }, .{ "-t", "--tags", &opt.tags },
                .{ "", "--no-tags", &opt.no_tags },  .{ "-p", "--prune", &opt.prune },   .{ "-h", "--heads", &opt.heads },
                .{ "", "--refs", &opt.refs_only },   .{ "", "--symref", &opt.symref },   .{ "", "--exit-code", &opt.exit_code },
                .{ "", "--get-url", &opt.url_only }, .{ "", "--atomic", &opt.atomic },   .{ "", "--single-branch", &opt.single },
                .{ "", "--all", &opt.all },
            };
            for (pairs) |pair| {
                if (eq(arg, pair[0]) or eq(arg, pair[1])) {
                    pair[2].* = true;
                    break;
                }
            } else {
                const key = std.mem.sliceTo(arg, '=');
                const branch = eq(key, "-b") or eq(key, "--branch");
                if (!branch and !eq(key, "--upload-pack") and !eq(key, "--receive-pack") and !eq(key, "--exec") and !eq(key, "-u")) return error.UnsupportedOption;
                const value = if (key.len < arg.len) arg[key.len + 1 ..] else blk: {
                    i += 1;
                    if (i >= args.len) return error.MissingArgument;
                    break :blk args[i];
                };
                if (branch) opt.branch = value else opt.program = value;
            }
        }
        if (eq(cmd, "clone") and opt.depth != 0 and !opt.no_single) opt.single = true;
        return opt;
    }
};
pub const RemoteRef = struct { name: Str, id: Oid, peeled: ?Oid = null };
pub const Remote = struct {
    depth: u31 = 0,
    cuts: shallow.Set = .empty,
    c: *Ctx,
    bundle: ?@import("export_bundle.zig").Bundle = null,
    conn: net.Connection,
    v2: bool = false,
    in: Input,
    w: *std.Io.Writer,
    caps: Str = "",
    head: ?Str = null,
    algo: object.Algo = .sha1,
    list: std.ArrayList(RemoteRef) = .empty,
    pub fn start(c: *Ctx, cfg: *const Config, endpoint: net.Endpoint, opt: Options, cmd: Str) !Remote {
        const a = c.gpa;
        const push = eq(cmd, "push");
        var ep = endpoint;
        ep.check(c, cfg);
        const local = ep.helper_url == null and eq(ep.scheme, "file");
        if (local) ep.path = try localPath(c, ep.path);
        const file = ep.path;
        if (local and !push and opt.program == null) {
            if (std.Io.Dir.cwd().statFile(c.io, file, .{})) |st| {
                if (st.kind == .file) {
                    const b = try @import("export_bundle.zig").Bundle.open(c, file);
                    errdefer b.close(c);
                    var result = Remote{ .c = c, .bundle = b, .algo = b.algo, .conn = undefined, .in = undefined, .w = undefined };
                    // Bundle transport advertises refs in reverse header order.
                    for (0..b.heads.items.len) |i| {
                        const ref = b.heads.items[b.heads.items.len - 1 - i];
                        try result.list.append(a, .{ .name = ref.name, .id = ref.id });
                    }
                    return result;
                }
            } else |_| {}
        }
        var conn = try net.Connection.open(c, cfg, ep, opt.program, push, opt.family, opt.verbose, cmd);
        errdefer conn.close();
        var self: Remote = .{ .c = c, .conn = conn, .in = .{ .c = c, .r = conn.r }, .w = conn.w };
        while (try self.in.next()) |line| {
            if (starts(line, "version ")) net.trace(c, cmd, '<', line);
            if (eq(line, "version 1")) continue;
            if (eq(line, "version 2") and !push) {
                try self.lsV2(cmd);
                break;
            }
            var split = std.mem.splitScalar(u8, line, 0);
            var fields = std.mem.splitScalar(u8, split.next().?, ' ');
            if (split.next()) |caps| {
                self.caps = caps;
                if (has(caps, "object-format=sha256")) self.algo = .sha256;
                var tokens = std.mem.tokenizeScalar(u8, caps, ' ');
                while (tokens.next()) |cap| if (starts(cap, "symref=HEAD:") and refs.valid(cap[12..], false, false)) {
                    self.head = cap[12..];
                };
            }
            const id = try Oid.parseHex(self.algo, fields.next().?);
            const name = fields.rest();
            if (eq(name, "capabilities^{}") or eq(name, ".have")) continue;
            if (std.mem.endsWith(u8, name, "^{}")) {
                if (self.list.items.len == 0 or !eq(self.list.getLast().name, name[0 .. name.len - 3])) return error.BadRef;
                self.list.items[self.list.items.len - 1].peeled = id;
            } else {
                if (!eq(name, "HEAD") and !(starts(name, "refs/") and refs.valid(name, false, false))) return error.BadRef;
                try self.list.append(a, .{ .name = name, .id = id });
            }
        }
        return self;
    }
    fn command(self: *Remote, name: Str) !void {
        try pkt.write(self.w, fmt(self.c, "command={s}\n", .{name}));
        if (self.algo == .sha256) try pkt.write(self.w, "object-format=sha256\n");
        try pkt.control(self.w, .delim);
    }
    fn lsV2(self: *Remote, cmd: Str) !void {
        self.v2 = true;
        var unborn = false;
        while (try self.in.next()) |cap| {
            if (eq(cap, "object-format=sha256")) self.algo = .sha256;
            if (eq(cap, "ls-refs=unborn")) unborn = true;
        }
        try self.command("ls-refs");
        try pkt.write(self.w, "peel\n");
        try pkt.write(self.w, "symrefs\n");
        if (unborn) try pkt.write(self.w, "unborn\n");
        if (eq(cmd, "clone")) {
            for ([_]Str{ "HEAD", "refs/heads/", "refs/tags/" }) |prefix| {
                const request = fmt(self.c, "ref-prefix {s}", .{prefix});
                net.trace(self.c, cmd, '>', request);
                try pkt.write(self.w, fmt(self.c, "{s}\n", .{request}));
            }
        }
        try flush(self.w);
        if (self.conn.http) |session| try session.post();
        while (try self.in.next()) |line| {
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            const id = fields.next() orelse return error.InvalidOid;
            const name = fields.next() orelse return error.BadRef;
            if (!eq(name, "HEAD") and !(starts(name, "refs/") and refs.valid(name, false, false))) return error.BadRef;
            var peeled: ?Oid = null;
            while (fields.next()) |attr| {
                if (starts(attr, "symref-target:") and eq(name, "HEAD") and refs.valid(attr[14..], false, false)) self.head = attr[14..];
                if (starts(attr, "peeled:")) peeled = try Oid.parseHex(self.algo, attr[7..]);
            }
            if (!eq(id, "unborn")) try self.list.append(self.c.gpa, .{ .name = name, .id = try Oid.parseHex(self.algo, id), .peeled = peeled });
        }
    }
    fn closeInput(self: *Remote) !void {
        try self.conn.closeInput();
    }
    fn finish(self: *Remote) !void {
        try self.conn.finish();
    }
    fn find(self: *Remote, name: Str) ?RemoteRef {
        for (self.list.items) |ref| if (eq(ref.name, name)) return ref;
        for (self.list.items) |ref| if (eq(short(ref.name), name)) return ref;
        if (self.bundle != null) if (Oid.parseHex(self.algo, name)) |id| {
            for (self.list.items) |ref| if (ref.id.eql(id)) return ref;
        } else |_| {};
        return null;
    }
    pub fn download(self: *Remote, r: *const Repo, wants: []const Oid) !?stream.Source {
        const c = self.c;
        if (self.bundle) |b| return try b.download(c, r);
        const w = self.w;
        var sent = std.AutoHashMapUnmanaged(Oid, void).empty;
        for (wants) |id| {
            if ((self.depth == 0 and r.hasObject(&id)) or (try sent.getOrPut(c.gpa, id)).found_existing) continue;
            if (self.v2) {
                if (sent.count() == 1) {
                    try self.command("fetch");
                    try pkt.write(w, "ofs-delta\n");
                    try pkt.write(w, "no-progress\n");
                }
                try pkt.write(w, fmt(c, "want {s}\n", .{hex(c, id)}));
                continue;
            }
            if (!has(self.caps, "side-band-64k")) return error.MissingSideband;
            const caps = if (sent.count() == 1) fmt(c, " side-band-64k{s}{s}", .{ if (has(self.caps, "ofs-delta")) @as(Str, " ofs-delta") else "", if (has(self.caps, "no-progress")) @as(Str, " no-progress") else "" }) else "";
            try pkt.write(w, fmt(c, "want {s}{s}\n", .{ hex(c, id), caps }));
        }
        const deepen = self.depth != 0 and sent.count() != 0;
        if (deepen and !self.v2 and !has(self.caps, "shallow")) return error.MissingCapability;
        if (deepen) try pkt.write(w, fmt(c, "deepen {d}\n", .{self.depth}));
        if (!self.v2 or sent.count() == 0) try flush(w);
        if (deepen and !self.v2 and self.conn.http == null) try shallow.read(self);
        if (sent.count() == 0) {
            try self.finish();
            return null;
        }
        var store: refs.Store = .{ .repo = r };
        var haves = std.AutoHashMapUnmanaged(Oid, void).empty;
        for (try store.list()) |ref| {
            if (deepen or haves.count() >= 32) break;
            const id = ref.value.oid orelse continue;
            if (!(try haves.getOrPut(c.gpa, id)).found_existing and (try r.readHeader(&id)).kind == .commit) try pkt.write(w, fmt(c, "have {s}\n", .{hex(c, id)}));
        }
        try pkt.write(w, "done\n");
        if (self.v2) try flush(w);
        try self.closeInput();
        if (deepen and !self.v2 and self.conn.http != null) try shallow.read(self);
        var reply = try self.in.next() orelse return error.BadResponse;
        if (deepen and self.v2 and eq(reply, "shallow-info")) {
            try shallow.read(self);
            reply = try self.in.next() orelse return error.BadResponse;
        }
        if (if (self.v2) !eq(reply, "packfile") else !eq(reply, "NAK") and !starts(reply, "ACK ")) return error.BadResponse;
        const data = try stream.Source.spool(c.io, r.commonDir(), r.algo);
        errdefer data.close();
        var buf: [65536]u8 = undefined;
        var writer = data.file.writer(c.io, &buf);
        while (true) {
            switch (try pkt.read(self.in.r, &self.in.buf)) {
                .flush => break,
                .data => |chunk| {
                    if (chunk.len == 0) return error.BadResponse;
                    if (chunk[0] == 2 or (writer.logicalPos() == 0 and starts(chunk, "ACK "))) continue;
                    if (chunk[0] != 1) return error.BadPack;
                    try writer.interface.writeAll(chunk[1..]);
                },
                else => return error.BadResponse,
            }
        }
        try self.finish();
        if (writer.logicalPos() == 0) return error.NoPack;
        try writer.interface.flush();
        return data;
    }
};
pub fn localPath(c: *Ctx, url: Str) !Str {
    if (starts(url, "file://")) {
        const raw = if (starts(url, "file://localhost/")) url[16..] else url[7..];
        if (!starts(raw, "/")) return error.UnsupportedHost;
        const buf = try c.gpa.dupe(u8, raw);
        const decoded = std.Uri.percentDecodeInPlace(buf);
        if (std.mem.indexOfScalar(u8, decoded, 0) != null) return error.BadPath;
        return decoded;
    }
    if (std.mem.indexOfScalar(u8, std.mem.sliceTo(url, '/'), ':') != null or url.len == 0 or url[0] == '-') return error.UnsupportedTransport;
    return url;
}
fn short(name: Str) Str {
    if (starts(name, "refs/heads/")) return name[11..];
    if (starts(name, "refs/tags/")) return name[10..];
    return name;
}
fn matches(name: Str, patterns: []const Str) bool {
    if (patterns.len == 0) return true;
    for (patterns) |p| {
        var at: usize = 0;
        while (at < name.len) {
            const part = name[at..];
            if (std.mem.indexOfScalar(u8, p, '*')) |i| {
                if (part.len >= p.len - 1 and starts(part, p[0..i]) and std.mem.endsWith(u8, part, p[i + 1 ..])) return true;
            } else if (eq(part, p)) return true;
            at += (std.mem.indexOfScalar(u8, part, '/') orelse break) + 1;
        }
    }
    return false;
}
fn ls(c: *Ctx, remote: *Remote, opt: Options, patterns: []const Str) !void {
    if (remote.bundle == null) {
        try flush(remote.w);
        try remote.finish();
    }
    var found = false;
    for (remote.list.items) |ref| {
        const heads = starts(ref.name, "refs/heads/");
        const tags = starts(ref.name, "refs/tags/");
        if (opt.refs_only and eq(ref.name, "HEAD")) continue;
        if ((opt.heads or opt.tags) and !(opt.heads and heads or opt.tags and tags)) continue;
        if (matches(ref.name, patterns)) {
            if (opt.symref and eq(ref.name, "HEAD")) if (remote.head) |target| try c.out.print("ref: {s}\tHEAD\n", .{target});
            try c.out.print("{x}\t{s}\n", .{ ref.id.bytes(), ref.name });
            found = true;
        }
        if (!opt.refs_only) if (ref.peeled) |id| {
            const name = fmt(c, "{s}^{{}}", .{ref.name});
            if (matches(name, patterns)) {
                try c.out.print("{x}\t{s}\n", .{ id.bytes(), name });
                found = true;
            }
        };
    }
    if (!found and opt.exit_code) return error.NoMatch;
}
fn client(c: *Ctx, cmd: Str, args: Args) anyerror!void {
    const opt = try Options.parse(c, cmd, args);
    const pos = opt.positional.items;
    var name: Str = if (pos.len > 0) pos[0] else "origin";
    const rest: []const Str = if (pos.len > 1) pos[1..] else &.{};
    const clone = eq(cmd, "clone");
    const push = eq(cmd, "push");
    if (clone and (pos.len == 0 or pos.len > 2)) return error.Usage;
    var fail: @import("repo.zig").OpenFailure = .{};
    var repo = if (clone) null else @import("repo.zig").open(c.io, c.gpa, c.env, &fail) catch null;
    const cfg = try @import("cmd_config.zig").read(c, if (repo) |*r| r else null);
    if (pos.len == 0) if (repo) |*r| {
        var s: refs.Store = .{ .repo = r };
        const head = try s.follow("HEAD");
        if (cfg.get(fmt(c, "branch.{s}", .{short(head.name)}), "remote")) |chosen| name = chosen else if (cfg.get("remote.origin", "url") == null) {
            var only: ?Str = null;
            for (cfg.entries.items) |e| if (starts(e.section, "remote.") and eq(e.key, "url")) {
                if (only != null) return error.NoDefaultRemote;
                only = e.section[7..];
            };
            name = only orelse return error.NoDefaultRemote;
        }
    };
    const section = fmt(c, "remote.{s}", .{name});
    const configured = cfg.get(section, "url");
    const url = if (push) cfg.get(section, "pushurl") orelse configured orelse name else configured orelse name;
    if (opt.url_only) return c.out.print("{s}\n", .{url});
    const ep = try net.Endpoint.parse(c, url);
    var remote = try Remote.start(c, &cfg, ep, opt, cmd);
    defer if (remote.bundle) |b| b.close(c) else remote.conn.close();
    if (eq(cmd, "ls-remote") and pos.len == 0 and !opt.quiet) try c.err.print("From {s}\n", .{url});
    if (eq(cmd, "ls-remote")) return ls(c, &remote, opt, rest);
    if (clone) return cloneRepo(c, &remote, opt, url, rest);
    const r = if (repo) |*value| value else return error.NotARepository;
    if (r.algo != remote.algo) return error.ObjectFormatMismatch;
    if (push) return send(c, &remote, r, opt, rest, url, cfg.get(section, "fetch"), name);
    return fetch(c, &remote, r, opt, rest, url, cfg.get(section, "fetch"), name);
}
const setFile = @import("cmd_config.zig").setFile;
fn cloneRepo(c: *Ctx, remote: *Remote, opt: Options, url: Str, rest: []const Str) !void {
    const a = c.gpa;
    const cwd = std.Io.Dir.cwd();
    const original = try std.process.currentPathAlloc(c.io, a);
    const ep = try net.Endpoint.parse(c, url);
    const local = ep.helper_url == null and eq(ep.scheme, "file");
    const file = if (local) try localPath(c, ep.path) else ep.path;
    const source = if (!local or starts(url, "file://")) url else if (eq(file, ".")) fmt(c, "{s}/.", .{original}) else try fs_path.resolve(a, &.{ original, file });
    const base = fs_path.basename(std.mem.trimEnd(u8, file, "/"));
    const stem = if (remote.bundle != null and std.mem.endsWith(u8, base, ".bundle")) base[0 .. base.len - 7] else if (std.mem.endsWith(u8, base, ".git")) base[0 .. base.len - 4] else base;
    const dest = if (rest.len != 0) rest[0] else if (opt.bare) fmt(c, "{s}.git", .{stem}) else stem;
    const head = remote.find("HEAD");
    var default = remote.head;
    if (default == null and head != null) for (remote.list.items) |ref| {
        if (starts(ref.name, "refs/heads/") and ref.id.eql(head.?.id)) {
            default = ref.name;
            break;
        }
    };
    if (remote.v2 and default == null and head == null) {
        const cfg = try @import("cmd_config.zig").read(c, null);
        if (cfg.get("init", "defaultBranch")) |name| {
            const candidate = fmt(c, "refs/heads/{s}", .{name});
            if (remote.find(candidate) != null) default = candidate;
        }
    }
    const chosen = if (opt.branch) |b| remote.find(fmt(c, "refs/heads/{s}", .{b})) orelse remote.find(fmt(c, "refs/tags/{s}", .{b})) orelse return error.UnknownBranch else if (default) |d| remote.find(d) else head;
    const branch = if (chosen) |ref| if (starts(ref.name, "refs/heads/")) short(ref.name) else null else null;
    if (dest.len == 0 or c.env.contains("GIT_DIR") or c.env.contains("GIT_WORK_TREE") or c.env.contains("GIT_INDEX_FILE")) return error.BadDestination;
    if (!opt.quiet) try c.err.print("Cloning into {s}'{s}'...\n", .{ if (opt.bare) @as(Str, "bare repository ") else "", dest });
    var made = true;
    if (fs_path.dirname(dest)) |parent| try cwd.createDirPath(c.io, parent);
    cwd.createDir(c.io, dest, .default_dir) catch |e| {
        if (e != error.PathAlreadyExists) return e;
        made = false;
        var dir = try cwd.openDir(c.io, dest, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(c.io);
        var it = dir.iterate();
        if (try it.next(c.io) != null) return error.NonEmptyDirectory;
    };
    errdefer if (made) cwd.deleteTree(c.io, dest) catch {};
    const root = try cwd.realPathFileAlloc(c.io, dest, a);
    var init_args: std.ArrayList([:0]const u8) = .empty;
    try init_args.append(a, "-q");
    if (opt.bare) try init_args.append(a, "--bare");
    if (remote.algo == .sha256) try init_args.append(a, "--object-format=sha256");
    // A detached bare clone sets HEAD explicitly. Avoid implicitly locking it
    // again when installing the branch named by init.defaultBranch.
    if (opt.bare and branch == null and chosen != null) {
        var n: usize = 0;
        while (remote.find(fmt(c, "refs/heads/unborn-{d}", .{n})) != null) n += 1;
        try init_args.appendSlice(a, &.{ "-b", try std.fmt.allocPrintSentinel(a, "unborn-{d}", .{n}, 0) });
    }
    if (remote.v2 and chosen == null and default != null and starts(default.?, "refs/heads/")) {
        try init_args.appendSlice(a, &.{ "-b", try a.dupeZ(u8, short(default.?)) });
        if (!opt.bare and !opt.no_checkout and remote.list.items.len > 0) try c.err.writeAll("warning: remote HEAD refers to nonexistent ref, unable to checkout\n");
    }
    if (branch) |b| try init_args.appendSlice(a, &.{ "-b", try a.dupeZ(u8, b) });
    try init_args.append(a, try a.dupeZ(u8, root));
    try @import("cmd_init.zig").execute(c, init_args.items);
    var repo = try t.open(c, if (opt.bare) root else fmt(c, "{s}/.git", .{root}));
    const config = fmt(c, "{s}/config", .{repo.path});
    try setFile(c, config, "remote.origin.url", source);
    if (!opt.bare) {
        const pattern = if (opt.single and branch != null) branch.? else "*";
        try setFile(c, config, "remote.origin.fetch", fmt(c, "+refs/heads/{s}:refs/remotes/origin/{s}", .{ pattern, pattern }));
        if (branch) |b| {
            try setFile(c, config, try std.fmt.allocPrintSentinel(a, "branch.{s}.remote", .{b}, 0), "origin");
            try setFile(c, config, try std.fmt.allocPrintSentinel(a, "branch.{s}.merge", .{b}, 0), chosen.?.name);
        }
    }
    if (opt.no_tags) try setFile(c, config, "remote.origin.tagOpt", "--no-tags");
    var wants: Ids = .empty;
    var updates: Updates = .empty;
    for (remote.list.items) |ref| {
        const selected = chosen != null and eq(chosen.?.name, ref.name);
        if (starts(ref.name, "refs/heads/")) {
            if (opt.single and !selected) continue;
            const name = if (opt.bare) ref.name else fmt(c, "refs/remotes/origin/{s}", .{short(ref.name)});
            try updates.append(a, .{ .name = name, .new = ref.id });
            if (!opt.bare and selected) try updates.append(a, .{ .name = ref.name, .new = ref.id });
        } else if (starts(ref.name, "refs/tags/") and (!opt.no_tags or selected)) {
            try updates.append(a, .{ .name = ref.name, .new = ref.id });
        } else continue;
        try wants.append(a, ref.id);
    }
    if (chosen) |ref| if (branch == null) {
        try wants.append(a, ref.id);
        try updates.append(a, .{ .name = "HEAD", .new = ref.peeled orelse ref.id, .no_deref = true });
    };
    if (!opt.bare) if (default) |name| {
        if (starts(name, "refs/heads/") and (!opt.single or (chosen != null and eq(chosen.?.name, name))) and remote.find(name) != null)
            try updates.append(a, .{ .name = "refs/remotes/origin/HEAD", .target = fmt(c, "refs/remotes/origin/{s}", .{short(name)}) });
    };
    remote.depth = opt.depth;
    const local_path = if (local and !starts(url, "file://") and opt.program == null) file else null;
    const p = try @import("clone_local.zig").download(remote, &repo, wants.items, local_path);
    defer if (p) |pack| pack.source.close();
    try t.installDepth(c, &repo, p, updates.items, wants.items, false, fmt(c, "clone: from {s}", .{source}), null, if (remote.depth == 0) null else &remote.cuts);
    if (remote.list.items.len == 0) try c.err.writeAll("warning: You appear to have cloned an empty repository.\n");
    if (!opt.bare and !opt.no_checkout and chosen != null) {
        var state = try @import("cmd_index.zig").initState(c, &repo, root);
        // Like git: fill the index and work tree only; no ORIG_HEAD or reset reflog entry.
        try @import("cmd_checkout.zig").execute(&state, "read-tree", &.{ "--reset", "-u", "HEAD" }, root);
        made = false;
        try @import("sign_hooks.zig").checkout(&state, null, chosen.?.peeled orelse chosen.?.id, true);
        if (state.code != 0) return error.Rejected;
    }
    if (local and !opt.quiet and remote.bundle == null and !starts(url, "file://")) try c.err.writeAll("done.\n");
    if (!opt.bare and !opt.no_checkout and opt.recurse.items.len > 0) {
        made = false;
        @import("cmd_sub.zig").afterClone(c, &repo, root, opt.recurse.items, opt.quiet, opt.shallow_submodules) catch |e| switch (e) {
            error.Reported, error.Refused => return error.Rejected,
            else => return e,
        };
    }
}
const RefSpec = struct {
    src: Str,
    dst: ?Str,
    force: bool,
    fn parse(input: Str) RefSpec {
        const force = starts(input, "+");
        var parts = std.mem.splitScalar(u8, input[@intFromBool(force)..], ':');
        const src = parts.next().?;
        return .{ .src = src, .dst = parts.next(), .force = force };
    }
    fn map(spec: RefSpec, c: *Ctx, name: Str) ?Str {
        const dst = spec.dst orelse return null;
        if (std.mem.indexOfScalar(u8, spec.src, '*')) |at| {
            if (name.len < spec.src.len - 1 or !starts(name, spec.src[0..at]) or !std.mem.endsWith(u8, name, spec.src[at + 1 ..])) return null;
            const i = std.mem.indexOfScalar(u8, dst, '*') orelse return null;
            return fmt(c, "{s}{s}{s}", .{ dst[0..i], name[at .. name.len - (spec.src.len - at - 1)], dst[i + 1 ..] });
        }
        return if (eq(name, spec.src) or eq(short(name), spec.src)) dst else null;
    }
};
fn full(c: *Ctx, name: Str, tag: bool) !Str {
    if (name.len == 0) return error.BadRef;
    const dest = if (starts(name, "refs/")) name else fmt(c, "refs/{s}/{s}", .{ if (tag) @as(Str, "tags") else "heads", name });
    if (!refs.valid(dest, false, false)) return error.BadRef;
    return dest;
}
const Selection = struct { ref: RemoteRef, dest: ?Str, merge: bool, force: bool, auto: bool = false };
fn fetch(c: *Ctx, remote: *Remote, r: *Repo, opt: Options, args: []const Str, url: Str, configured: ?Str, remote_name: Str) !void {
    const a = c.gpa;
    const cfg = try refs.readConfig(r);
    var store: refs.Store = .{ .repo = r };
    const head = try store.follow("HEAD");
    const branch = fmt(c, "branch.{s}", .{short(head.name)});
    const merge = if (eq(cfg.get(branch, "remote") orelse remote_name, remote_name)) cfg.get(branch, "merge") else null;
    const default = RefSpec.parse(configured orelse "HEAD");
    const specs = if (args.len > 0) args else &[_]Str{configured orelse "HEAD"};
    var selected: std.ArrayList(Selection) = .empty;
    var updates: Updates = .empty;
    const zero: Oid = .{ .algo = r.algo };
    for (specs) |raw| {
        const spec = RefSpec.parse(raw);
        const wildcard = std.mem.indexOfScalar(u8, spec.src, '*') != null;
        const single = if (wildcard) null else remote.find(spec.src) orelse return error.NoSuchRemoteRef;
        for (remote.list.items) |ref| {
            if (single) |one| {
                if (!eq(one.name, ref.name)) continue;
            }
            const dest = spec.map(c, ref.name);
            if (wildcard and dest == null) continue;
            const mapping = default.map(c, ref.name);
            const integrate = !wildcard or eq(merge orelse "", ref.name);
            try selected.append(a, .{ .ref = ref, .dest = dest orelse mapping, .merge = integrate, .force = spec.force or opt.force });
            if (mapping != null and dest != null and !eq(mapping.?, dest.?)) try updates.append(a, .{ .name = mapping.?, .new = ref.id, .no_deref = true });
        }
        if (opt.prune and wildcard) {
            const reverse: RefSpec = .{ .src = spec.dst orelse return error.BadRefspec, .dst = spec.src, .force = false };
            for (try store.list()) |local| {
                if (local.value.target != null) continue;
                const src = reverse.map(c, local.name) orelse continue;
                if (remote.find(src) == null) {
                    if (eq(local.name, head.name) and !refs.boolean(cfg.get("core", "bare"), false)) return error.CurrentBranch;
                    try updates.append(a, .{ .name = local.name, .old = local.value.oid, .new = zero, .no_deref = true });
                }
            }
        }
    }
    var wants: Ids = .empty;
    for (selected.items) |item| try wants.append(a, item.ref.id);
    const primary = wants.items.len;
    const follow = opt.tags or (!opt.no_tags and !eq(cfg.get(fmt(c, "remote.{s}", .{remote_name}), "tagOpt") orelse "", "--no-tags") and (for (specs) |spec| {
        if (RefSpec.parse(spec).dst != null) break true;
    } else false));
    if (follow) outer: for (remote.list.items) |ref| {
        if (!starts(ref.name, "refs/tags/")) continue;
        for (selected.items) |item| if (eq(item.ref.name, ref.name)) continue :outer;
        if (!opt.tags and (try store.raw(ref.name)).oid != null) continue;
        try selected.append(a, .{ .ref = ref, .dest = ref.name, .merge = false, .force = opt.force, .auto = !opt.tags });
        if (opt.tags or ref.peeled != null) try wants.append(a, ref.id);
    };
    remote.depth = opt.depth;
    const data = try remote.download(r, wants.items);
    defer if (data) |src| src.close();
    const p = if (data) |src| try src.scan(a, r.pack_cache.bases.limit) else null;
    var graph: t.Graph = .{ .repo = r, .cuts = if (remote.depth == 0) null else &remote.cuts, .incoming = if (p) |*value| value else null };
    try graph.walk(wants.items[0..primary], false, null);
    var output: std.Io.Writer.Allocating = .init(a);
    var clean = std.mem.trimEnd(u8, url, "/");
    if (std.mem.endsWith(u8, clean, ".git")) clean = clean[0 .. clean.len - 4];
    var changed = updates.items.len != 0;
    for ([_]bool{ true, false }) |integrate| {
        for (selected.items) |item| {
            if (item.merge != integrate) continue;
            const ref = item.ref;
            if (item.auto and !graph.seen.contains(ref.peeled orelse ref.id) and !r.hasObject(&(ref.peeled orelse ref.id))) continue;
            const tag = starts(ref.name, "refs/tags/");
            const desc = if (eq(ref.name, "HEAD")) "" else fmt(c, "{s} '{s}' of ", .{ if (tag) @as(Str, "tag") else "branch", short(ref.name) });
            try output.writer.print("{x}\t{s}\t{s}{s}\n", .{ ref.id.bytes(), if (integrate) @as(Str, "") else "not-for-merge", desc, clean });
            const target = item.dest orelse continue;
            if (target.len == 0) continue;
            const dest = try full(c, target, false);
            if (eq(dest, head.name) and !refs.boolean(cfg.get("core", "bare"), false)) return error.CurrentBranch;
            const old = (try store.raw(dest)).oid orelse zero;
            if (old.eql(ref.id)) continue;
            if (!item.force and !old.eql(zero)) {
                if (starts(dest, "refs/tags/") or (starts(dest, "refs/heads/") and !try graph.ancestor(old, ref.id))) return error.NonFastForward;
            }
            try updates.append(a, .{ .name = dest, .old = old, .new = ref.id, .no_deref = true });
            changed = true;
        }
    }
    try t.installDepth(c, r, p, updates.items, wants.items[0..primary], false, "fetch", if (opt.no_fetch_head) null else output.written(), if (remote.depth == 0) null else &remote.cuts);
    if (!opt.quiet and (changed or args.len > 0 or configured == null)) try c.err.print("From {s}\n", .{clean});
    if (!opt.quiet) try @import("sub_recurse.zig").tracking(c, r, updates.items);
    try @import("sub_recurse.zig").fetch(c, r, updates.items, opt.fetch_recurse, opt.quiet, opt.no_fetch_head);
}
const Change = struct { hook_src: Str, src: Str, dst: Str, old: Oid, new: Oid, forced: bool = false };
fn reject(c: *Ctx, url: Str, change: Change, reason: Str) !void {
    try c.err.print("To {s}\n ! [rejected]        {s} -> {s} ({s})\nerror: failed to push some refs to '{s}'\n", .{ url, short(change.src), short(change.dst), reason, url });
    if (eq(reason, "non-fast-forward")) try c.err.writeAll("hint: Updates were rejected because the tip of your current branch is behind\n" ++
        "hint: its remote counterpart. If you want to integrate the remote changes,\n" ++
        "hint: use 'git pull' before pushing again.\n" ++
        "hint: See the 'Note about fast-forwards' in 'git push --help' for details.\n");
    return error.Rejected;
}
pub fn send(c: *Ctx, remote: *Remote, r: *Repo, opt: Options, args: []const Str, url: Str, tracking: ?Str, remote_name: Str) !void {
    const a = c.gpa;
    const zero: Oid = .{ .algo = r.algo };
    const w = remote.w;
    var store: refs.Store = .{ .repo = r };
    const head = try store.follow("HEAD");
    if (!has(remote.caps, "report-status") or (opt.atomic and !has(remote.caps, "atomic"))) return error.MissingCapability;
    if (opt.delete and (args.len == 0 or opt.tags or opt.all)) return error.Usage;
    var specs: std.ArrayList(Str) = .empty;
    for (args) |arg| {
        const spec = RefSpec.parse(arg);
        if (std.mem.indexOfScalar(u8, spec.src, '*') != null) {
            if (opt.delete or spec.dst == null) return error.BadRefspec;
            for (try store.list()) |ref| if (spec.map(c, ref.name)) |dst| {
                try specs.append(a, fmt(c, "{s}{s}:{s}", .{ if (spec.force) @as(Str, "+") else "", ref.name, dst }));
            };
        } else try specs.append(a, arg);
    }
    if (opt.tags or opt.all) {
        for (try store.list()) |ref| {
            if ((opt.tags and starts(ref.name, "refs/tags/")) or (opt.all and starts(ref.name, "refs/heads/"))) try specs.append(a, ref.name);
        }
    } else if (args.len == 0 and opt.plumbing) {
        for (try store.list()) |ref| {
            if (starts(ref.name, "refs/heads/") and remote.find(ref.name) != null) try specs.append(a, ref.name);
        }
        if (specs.items.len == 0) {
            try c.err.writeAll("No refs in common and none specified; doing nothing.\nPerhaps you should specify a branch.\nfatal: the remote end hung up unexpectedly\n");
            return error.Reported;
        }
    } else if (args.len == 0) {
        if (!starts(head.name, "refs/heads/")) return error.DetachedHead;
        const cfg = try refs.readConfig(r);
        const branch = fmt(c, "branch.{s}", .{short(head.name)});
        // push.default: "simple" (the default) acts like "current" when the
        // push goes to a remote other than the branch's fetch remote
        // (a triangular workflow); otherwise it needs a same-named upstream.
        const mode = cfg.get("push", "default") orelse "simple";
        const triangular = !eq(remote_name, cfg.get(branch, "remote") orelse "origin");
        if (eq(mode, "nothing")) return error.NoRefspec;
        if (eq(mode, "matching")) {
            // Every local branch that already exists by the same name on the remote.
            for (try store.list()) |ref| {
                if (starts(ref.name, "refs/heads/") and remote.find(ref.name) != null) try specs.append(a, ref.name);
            }
        } else {
            if (!eq(mode, "current") and !(eq(mode, "simple") and triangular)) {
                const upstream = cfg.get(branch, "merge");
                if (upstream == null or (!eq(mode, "upstream") and !eq(upstream.?, head.name))) return error.NoUpstream;
            }
            try specs.append(a, if (eq(mode, "upstream")) fmt(c, "{s}:{s}", .{ head.name, cfg.get(branch, "merge").? }) else head.name);
        }
    }
    var changes: std.ArrayList(Change) = .empty;
    var wants: Ids = .empty;
    var haves: Ids = .empty;
    var local: Updates = .empty;
    var graph: t.Graph = .{ .repo = r };
    for (specs.items) |raw| {
        const spec = RefSpec.parse(raw);
        if (std.mem.count(u8, raw, ":") > 1) return error.BadRefspec;
        if (opt.delete and spec.dst != null) return error.BadRefspec;
        const deleting = opt.delete or spec.src.len == 0;
        const src = if (deleting) "" else if (eq(spec.src, "HEAD")) head.name else spec.src;
        const found = if (deleting) null else store.lookup(src);
        if (found != null and found.?.ambiguous) return error.Ambiguous;
        const new = if (deleting) zero else if (found) |m| m.oid else try refs.resolve(r, src, null);
        const target = if (opt.delete) spec.src else spec.dst orelse if (found) |m| m.name else return error.BadRefspec;
        const dst = if (remote.find(target)) |ref| ref.name else try full(c, target, found != null and starts(found.?.name, "refs/tags/"));
        if (!starts(dst, "refs/")) return error.BadRef;
        const old = if (remote.find(dst)) |ref| ref.id else zero;
        if (deleting and old.eql(zero)) {
            try c.err.print("error: unable to delete '{s}': remote ref does not exist\nerror: failed to push some refs to '{s}'\n", .{ target, url });
            return error.Rejected;
        }
        if (deleting and !has(remote.caps, "delete-refs")) return error.DeleteUnsupported;
        if (old.eql(new)) continue;
        var change: Change = .{ .hook_src = if (deleting) "(delete)" else if (eq(spec.src, "HEAD")) "HEAD" else if (found) |match| match.name else src, .src = if (eq(spec.src, "HEAD")) "HEAD" else src, .dst = dst, .old = old, .new = new };
        if (!deleting and !old.eql(zero)) {
            const reason: ?Str = if (starts(dst, "refs/tags/")) "already exists" else if (!r.hasObject(&old)) "fetch first" else if (!try graph.ancestor(old, new)) "non-fast-forward" else null;
            if (reason) |why| {
                if (!spec.force and !opt.force) {
                    try flush(w);
                    try remote.finish();
                    if (opt.plumbing) {
                        try c.err.print("To {s}\n ! [rejected]        {s} -> {s} ({s})\n", .{ url, short(change.src), short(change.dst), why });
                        return error.Rejected;
                    }
                    return reject(c, url, change, why);
                }
                change.forced = true;
            }
        }
        for (changes.items) |other| if (eq(other.dst, dst)) return error.DuplicateDestination;
        try changes.append(a, change);
        if (!deleting) try wants.append(a, new);
        if (tracking) |pattern| if (RefSpec.parse(pattern).map(c, dst)) |name| {
            try local.append(a, .{ .name = name, .new = new, .no_deref = true });
        };
    }
    for (remote.list.items) |ref| if (r.hasObject(&ref.id)) try haves.append(a, ref.id);
    const push_cfg = try @import("cmd_config.zig").read(c, r);
    if (opt.verify and !opt.plumbing and !try @import("sign_hooks.zig").push(c, r, push_cfg, remote_name, url, changes.items)) {
        try flush(w);
        try remote.finish();
        try c.err.print("error: failed to push some refs to '{s}'\n", .{url});
        return error.Rejected;
    }
    if (if (opt.plumbing) null else opt.push_recurse orelse push_cfg.get("push", "recursesubmodules")) |mode| {
        const name = if (tracking != null and opt.positional.items.len > 0) opt.positional.items[0] else null;
        @import("sub_push.zig").check(c, r, mode, name, args, wants.items, haves.items) catch |err| switch (err) {
            error.Reported => {
                try flush(w);
                try remote.finish();
                // Git's local receiver reports EOF when the sender aborts.
                try c.err.writeAll("fatal: the remote end hung up unexpectedly\n");
                return error.Reported;
            },
            else => return err,
        };
    }
    if (opt.dry_run) {
        try flush(w);
        try remote.finish();
    } else {
        const ofs = has(remote.caps, "ofs-delta");
        const caps = fmt(c, "\x00 report-status{s}{s}", .{ if (opt.atomic) @as(Str, " atomic") else "", if (ofs) @as(Str, " ofs-delta") else "" });
        for (changes.items, 0..) |item, i| try pkt.write(w, fmt(c, "{x} {x} {s}{s}", .{ item.old.bytes(), item.new.bytes(), item.dst, if (i == 0) caps else "" }));
        try flush(w);
        if (changes.items.len == 0) {
            try remote.finish();
            if (!opt.quiet) try c.err.writeAll("Everything up-to-date\n");
            return;
        }
        if (wants.items.len > 0) try t.encode(r, wants.items, haves.items, ofs, w);
        try remote.closeInput();
        const result = try remote.in.next() orelse return error.NoStatus;
        if (!eq(result, "unpack ok")) return error.UnpackFailed;
        var rejected = false;
        for (changes.items) |change| {
            const status = try remote.in.next() orelse return error.NoStatus;
            if (eq(status, fmt(c, "ok {s}", .{change.dst}))) continue;
            const prefix = fmt(c, "ng {s} ", .{change.dst});
            if (!starts(status, prefix)) return error.BadStatus;
            if (!rejected) try c.err.print("To {s}\n", .{url});
            rejected = true;
            try c.err.print(" ! [remote rejected] {s} -> {s} ({s})\n", .{ short(change.src), short(change.dst), status[prefix.len..] });
        }
        if (try remote.in.next() != null) return error.ExtraStatus;
        try remote.finish();
        if (rejected) {
            if (!opt.plumbing) try c.err.print("error: failed to push some refs to '{s}'\n", .{url});
            return error.Rejected;
        }
        if (local.items.len > 0) try t.install(c, r, null, local.items, &.{}, false, "update by push", null);
    }
    if (changes.items.len == 0) return c.err.writeAll("Everything up-to-date\n");
    if (!opt.quiet) {
        try c.err.print("To {s}\n", .{url});
        for (changes.items) |change| {
            const dst = short(change.dst);
            if (change.new.eql(zero)) {
                try c.err.print(" - [deleted]         {s}\n", .{dst});
                continue;
            }
            const kind = if (starts(change.dst, "refs/tags/")) @as(Str, "[new tag]") else "[new branch]";
            const summary = if (change.old.eql(zero)) kind else fmt(c, "{s}{s}{s}", .{ hex(c, change.old)[0..7], if (change.forced) @as(Str, "...") else "..", hex(c, change.new)[0..7] });
            try c.err.print(" {c} {s:<17} {s} -> {s}{s}\n", .{ if (change.old.eql(zero)) @as(u8, '*') else if (change.forced) @as(u8, '+') else ' ', summary, short(change.src), dst, if (change.forced) @as(Str, " (forced update)") else "" });
        }
    }
}
