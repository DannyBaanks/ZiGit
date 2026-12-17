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
    for ([_]Str{ "upload-pack", "receive-pack" }) |name| if (eq(cmd, name)) return true;
    return false;
}
pub fn run(c: *Ctx, cmd: Str, args: Args) void {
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
fn advertise(c: *Ctx, s: *refs.Store, push: bool, v2: bool, opts: []const Str) !void {
    const w = c.out;
    const head = try s.follow("HEAD");
    const sym = if (eq(head.name, "HEAD")) "" else fmt(c, " symref=HEAD:{s}", .{head.name});
    const caps = fmt(c, "\x00{s} object-format={s}", .{ if (push) @as(Str, "report-status atomic delete-refs ofs-delta") else fmt(c, "multi_ack_detailed side-band-64k ofs-delta no-progress{s}", .{sym}), @tagName(s.repo.algo) });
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
    budget: usize = 16 << 20,
    fn next(in: *Input) !?Str {
        const p = try pkt.read(in.r, &in.buf);
        switch (p) {
            .flush => return null,
            .delim => return error.Delimiter,
            .data => |data| {
                in.budget = std.math.sub(usize, in.budget, data.len + 32) catch return error.TooLarge;
                return std.mem.trimEnd(u8, try in.c.gpa.dupe(u8, data), "\n");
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
    var done = false;
    var tips = std.AutoHashMapUnmanaged(Oid, void).empty;
    for (try s.list()) |ref| if (ref.value.oid) |id| try tips.put(c.gpa, id, {});
    if ((try s.follow("HEAD")).value.oid) |id| try tips.put(c.gpa, id, {});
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
        } else if (eq(line, "done")) done = true;
    }
    if (wants.items.len == 0) return;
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
        try pkt.write(w, "packfile\n");
    } else {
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
    var data = try t.encode(r, wants.items, haves.items, v2 or has(caps, "ofs-delta"));
    if (!v2 and !has(caps, "side-band-64k")) return w.writeAll(data);
    while (data.len > 0) {
        const n = @min(pkt.max - 1, data.len);
        try w.print("{x:0>4}\x01", .{n + 5});
        try w.writeAll(data[0..n]);
        data = data[n..];
    }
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
        if (!new.eql(zero)) needs_pack = true;
        if (!refs.boolean(cfg.get("core", "bare"), false) and eq(name, head.name)) {
            const mode = cfg.get("receive", if (new.eql(zero)) "denyDeleteCurrent" else "denyCurrentBranch") orelse "refuse";
            if (!eq(mode, "ignore") and !eq(mode, "warn") and refs.boolean(mode, true)) reason = if (new.eql(zero)) "deletion of the current branch prohibited" else "branch is currently checked out";
        }
        if (new.eql(zero) and refs.boolean(cfg.get("receive", "denyDeletes"), false)) reason = "deletion prohibited";
        try list.append(c.gpa, .{ .name = name, .old = old, .new = new, .no_deref = true });
    }
    if (list.items.len == 0) return;
    const data = if (needs_pack) try in.r.allocRemaining(c.gpa, .limited(@import("pack.zig").limit)) else "";
    var unpack: Str = "ok";
    if (reason == null) t.install(c, r, data, list.items, &.{}, refs.boolean(cfg.get("receive", "denyNonFastForwards"), false), "push") catch |e| {
        reason = switch (e) {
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
    var repo = t.open(c, dir) catch try t.open(c, fmt(c, "{s}/.git", .{dir}));
    var s: refs.Store = .{ .repo = &repo };
    const protocol = c.env.get("GIT_PROTOCOL") orelse "";
    const v2 = !push and starts(protocol, "version=2");
    var buf: [8192]u8 = undefined;
    var file = std.Io.File.stdin().readerStreaming(c.io, &buf);
    var in: Input = .{ .c = c, .r = &file.interface };
    if (!rpc or only) {
        if (v2) {
            try pkt.write(c.out, "version 2\n");
            try pkt.write(c.out, "ls-refs=unborn\n");
            try pkt.write(c.out, "fetch\n");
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
