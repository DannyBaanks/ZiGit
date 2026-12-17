//! Traverse parents before children. Object marks are shared by all refs,
//! while the marks file exported by fast-export records commits only.
const std = @import("std");
const mem = std.mem;
const State = @import("export_fast.zig").State;
const log = @import("log.zig");
const refs = @import("refs.zig");
const Oid = @import("object.zig").Oid;
const idx = @import("index.zig");
const tr = @import("transport.zig");
const eq = tr.eq;
const starts = tr.starts;
const fmt = tr.fmt;
const Str = []const u8;
const Map = std.AutoHashMapUnmanaged(Oid, u64);
const Tip = struct { name: Str, id: Oid, commit: Oid };
const Export = struct {
    s: *State,
    w: *std.Io.Writer,
    marks: Map = .empty,
    sources: std.AutoHashMapUnmanaged(Oid, Str) = .empty,
    heads: std.StringHashMapUnmanaged(Oid) = .empty,
    original: bool = false,
    full: bool = false,
    no_data: bool = false,
    mark_tags: bool = false,
    excluded: bool = false,
    fake: bool = false,
    progress: usize = 0,
    count: usize = 0,
    signed: Str = "abort",
    filtered: Str = "abort",
    reencode: Str = "abort",
    paths: []const [:0]const u8 = &.{},

    fn update(x: *Export) !void {
        x.count += 1;
        if (x.progress != 0 and x.count % x.progress == 0) try x.w.print("progress {d} objects\n", .{x.count});
    }
    fn label(x: *Export, id: Oid) !Str {
        return if (x.marks.get(id)) |m| fmt(x.s.c, ":{d}", .{m}) else tr.hex(x.s.c, id);
    }
    fn assign(x: *Export, id: Oid, keep: bool) !void {
        const s = x.s;
        s.max = try std.math.add(u64, s.max, 1);
        try x.marks.put(s.c.gpa, id, s.max);
        if (keep) try s.mark(s.max, id);
        try x.w.print("mark :{d}\n", .{s.max});
    }
    fn originalId(x: *Export, id: Oid) !void {
        if (x.original) try x.w.print("original-oid {x}\n", .{id.bytes()});
    }
    fn blob(x: *Export, id: Oid) !void {
        if (x.no_data or x.marks.contains(id)) return;
        var r = x.s.r.*;
        r.gpa = std.heap.smp_allocator;
        const obj = try r.readObject(&id);
        defer obj.deinit(r.gpa);
        if (obj.kind != .blob) return error.ExpectedBlob;
        try x.w.writeAll("blob\n");
        try x.assign(id, false);
        try x.originalId(id);
        try x.w.print("data {d}\n{s}\n", .{ obj.data.len, obj.data });
        try x.update();
    }
    fn matches(x: *Export, path: Str) bool {
        if (x.paths.len == 0) return true;
        for (x.paths) |p| if (eq(path, p) or @import("worktree.zig").below(path, p)) return true;
        return false;
    }
    fn record(x: *Export, rec: *const log.Record) !void {
        const s = x.s;
        const a = s.c.gpa;
        const branch = x.sources.get(rec.oid) orelse return error.MissingSource;
        var parents: std.ArrayList(Oid) = .empty;
        for (rec.parents) |id| if (x.excluded or x.marks.contains(id)) {
            try parents.append(a, id);
        };
        var old = idx.Index{};
        var cur = idx.Index{};
        if (parents.items.len > 0 and !x.full) {
            const parent = try log.Record.read(s.r, parents.items[0]);
            try s.flatten(&old, parent.tree, "", 0);
        }
        try s.flatten(&cur, rec.tree, "", 0);
        var changes: std.ArrayList(idx.Entry) = .empty;
        for (old.entries.items) |e| if (x.matches(e.path) and cur.find(e.path) == null) {
            var deleted = e;
            deleted.stat.mode = 0;
            try changes.append(a, deleted);
        };
        for (cur.entries.items) |e| {
            if (!x.matches(e.path)) continue;
            if (old.find(e.path)) |before| if (before.stat.mode == e.stat.mode and before.oid.eql(e.oid)) continue;
            try changes.append(a, e);
        }
        mem.sort(idx.Entry, changes.items, {}, struct {
            fn less(_: void, l: idx.Entry, r: idx.Entry) bool {
                if (l.path.len != r.path.len and (starts(l.path, r.path) or starts(r.path, l.path))) return l.path.len > r.path.len;
                return mem.lessThan(u8, l.path, r.path);
            }
        }.less);
        for (changes.items) |e| if (e.stat.mode != 0 and e.stat.mode != 0o160000) try x.blob(e.oid);
        if (rec.parents.len == 0) try x.w.print("reset {s}\n", .{branch});
        try x.w.print("commit {s}\n", .{branch});
        try x.assign(rec.oid, true);
        try x.originalId(rec.oid);
        var message = rec.message;
        var headers = mem.splitScalar(u8, rec.headers, '\n');
        while (headers.next()) |line| {
            if (starts(line, "encoding ") and !std.ascii.eqlIgnoreCase(line[9..], "utf-8") and eq(x.reencode, "abort")) return error.EncodedCommit;
            if (starts(line, "encoding ") and eq(x.reencode, "yes") and std.ascii.eqlIgnoreCase(line[9..], "iso-8859-7")) {
                if (try greek(a, message)) |converted| {
                    message = converted;
                    continue;
                }
            }
            if (starts(line, "author ") or starts(line, "committer ") or starts(line, "encoding ")) try x.w.print("{s}\n", .{line});
        }
        try x.w.print("data {d}\n{s}", .{ message.len, message });
        if (message.len == 0 or message[message.len - 1] != '\n') try x.w.writeByte('\n');
        for (parents.items, 0..) |id, i| try x.w.print("{s} {s}\n", .{ if (i == 0) @as(Str, "from") else "merge", try x.label(id) });
        if (x.full) try x.w.writeAll("deleteall\n");
        for (changes.items) |e| {
            if (e.stat.mode == 0) try x.w.writeAll("D ") else try x.w.print("M {o} {s} ", .{ e.stat.mode, try x.label(e.oid) });
            try quoted(x.w, e.path);
            try x.w.writeByte('\n');
        }
        try x.w.writeByte('\n');
        try x.heads.put(a, branch, rec.oid);
        try x.update();
    }
    fn tag(x: *Export, tip: Tip) !void {
        const raw = (try x.s.read(tip.id)).data;
        const split = mem.indexOf(u8, raw, "\n\n") orelse raw.len;
        var headers = mem.splitScalar(u8, raw[0..split], '\n');
        const first = headers.next() orelse return error.BadTag;
        if (!starts(first, "object ")) return error.BadTag;
        const id = try Oid.parseHex(tip.id.algo, first[7..]);
        if (!x.marks.contains(id)) {
            if (eq(x.filtered, "drop")) return;
            if (!eq(x.filtered, "rewrite")) return error.FilteredTag;
        }
        var msg: Str = raw[@min(split + 2, raw.len)..];
        if (mem.indexOf(u8, msg, "-----BEGIN PGP SIGNATURE-----")) |at| {
            if (eq(x.signed, "abort")) return error.SignedTag;
            if (starts(x.signed, "warn")) try x.s.c.err.print("warning: signed tag {s}\n", .{tip.name});
            if (mem.endsWith(u8, x.signed, "strip")) msg = msg[0..at];
        }
        try x.w.print("tag {s}\n", .{if (starts(tip.name, "refs/tags/")) tip.name[10..] else tip.name});
        if (x.mark_tags) try x.assign(tip.id, false);
        try x.w.print("from {s}\n", .{try x.label(id)});
        try x.originalId(tip.id);
        while (headers.next()) |h| {
            if (starts(h, "tagger ")) {
                try x.w.print("{s}\n", .{h});
                break;
            }
        } else if (x.fake) try x.w.writeAll("tagger Unspecified Tagger <unspecified-tagger> 0 +0000\n");
        try x.w.print("data {d}\n{s}\n", .{ msg.len, msg });
    }
};

fn quoted(w: *std.Io.Writer, path: Str) !void {
    if (mem.indexOfScalar(u8, path, ' ') != null) {
        for (path) |b| {
            if (b < 32 or b >= 127 or b == '"' or b == '\\') break;
        } else return w.print("\"{s}\"", .{path});
    }
    try @import("cmd_index.zig").quoted(w, path, true);
}

pub fn run(s: *State, args: []const [:0]const u8) !void {
    const c = s.c;
    const a = c.gpa;
    const w = c.out;
    var x = Export{ .s = s, .w = w };
    var store = refs.Store{ .repo = s.r };
    var set = @import("history.zig").Set{ .store = &store, .err = c.err };
    var done = false;
    var first = false;
    var refspec: ?Str = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--")) {
            x.paths = args[i + 1 ..];
            break;
        }
        if (eq(arg, "-C") or eq(arg, "-M")) {
            continue;
        } else if (eq(arg, "--use-done-feature")) {
            done = true;
        } else if (eq(arg, "--show-original-ids")) {
            x.original = true;
        } else if (eq(arg, "--full-tree")) {
            x.full = true;
        } else if (eq(arg, "--no-data")) {
            x.no_data = true;
        } else if (eq(arg, "--reference-excluded-parents")) {
            x.excluded = true;
        } else if (eq(arg, "--mark-tags")) {
            x.mark_tags = true;
        } else if (eq(arg, "--fake-missing-tagger")) {
            x.fake = true;
        } else if (eq(arg, "--first-parent")) {
            first = true;
        } else if (starts(arg, "--signed-tags=")) {
            x.signed = arg[14..];
        } else if (starts(arg, "--tag-of-filtered-object=")) {
            x.filtered = arg[25..];
        } else if (starts(arg, "--reencode=")) {
            x.reencode = arg[11..];
        } else if (starts(arg, "--progress=")) {
            x.progress = try std.fmt.parseInt(usize, arg[11..], 10);
        } else if (starts(arg, "--refspec=")) {
            refspec = arg[10..];
        } else if (eq(arg, "--refspec")) {
            i += 1;
            if (i == args.len) return error.Usage;
            refspec = args[i];
        } else if (starts(arg, "--") and try s.options(arg[2..])) continue else try set.parse(arg);
    }
    if (x.paths.len != 0 and s.marks.count() != 0) x.full = true;
    if (done) try w.writeAll("feature done\n");
    var it = s.marks.iterator();
    while (it.next()) |item| {
        if ((try s.r.readHeader(item.value_ptr)).kind == .commit) try x.marks.put(a, item.value_ptr.*, item.key_ptr.*);
    }
    var walk = log.Walker{ .repo = s.r };
    var tips: std.ArrayList(Tip) = .empty;
    var known: std.StringHashMapUnmanaged(void) = .empty;
    for (set.tips.items) |tip| {
        const id = try refs.peel(s.r, tip.id, .commit);
        if (tip.negative) {
            try walk.exclude(id);
            continue;
        }
        var name = if (store.lookup(tip.name)) |m| m.name else tip.name;
        if (refspec) |spec| {
            const src = mem.sliceTo(spec, ':');
            if (src.len < spec.len and eq(src, name)) name = spec[src.len + 1 ..];
        }
        if ((try known.getOrPut(a, name)).found_existing) continue;
        try tips.append(a, .{ .name = name, .id = tip.id, .commit = id });
        if (!x.sources.contains(id)) try x.sources.put(a, id, name);
        try walk.include(id);
    }
    const records = try walk.walk(.{ .order = .topo, .first_parent = first });
    for (records) |rec| {
        const source = x.sources.get(rec.oid) orelse return error.MissingSource;
        for (rec.parents) |id| if (!x.sources.contains(id)) {
            try x.sources.put(a, id, source);
        };
    }
    const before = s.max;
    var reverse = mem.reverseIterator(records);
    while (reverse.next()) |rec| if (!x.marks.contains(rec.oid)) try x.record(rec);
    var extra = mem.reverseIterator(tips.items);
    while (extra.next()) |tip| {
        if (!tip.id.eql(tip.commit)) continue;
        if (x.heads.get(tip.name)) |head| if (head.eql(tip.id)) continue;
        const target = if (x.marks.contains(tip.id)) tip.id else Oid{ .algo = s.r.algo };
        try w.print("reset {s}\nfrom {s}\n\n", .{ tip.name, try x.label(target) });
        try x.update();
    }
    var tags = mem.reverseIterator(tips.items);
    while (tags.next()) |tip| if (!tip.id.eql(tip.commit)) try x.tag(tip);
    if (refspec) |spec| if (starts(spec, ":")) try w.print("reset {s}\nfrom {x}\n\n", .{ spec[1..], (Oid{ .algo = s.r.algo }).bytes() });
    if (done) try w.writeAll("done\n");
    try w.flush();
    if (s.max != before) try s.save();
}

// ISO 8859-7:2003. Undefined bytes preserve the original message and header.
fn greek(a: mem.Allocator, message: Str) !?Str {
    var out: std.Io.Writer.Allocating = .init(a);
    for (message) |b| {
        const point: u21 = switch (b) {
            0xa1 => 0x2018,
            0xa2 => 0x2019,
            0xa4 => 0x20ac,
            0xa5 => 0x20af,
            0xaa => 0x37a,
            0xaf => 0x2015,
            0xae, 0xd2, 0xff => return null,
            0xb4...0xb6, 0xb8...0xba, 0xbc, 0xbe...0xd1, 0xd3...0xfe => @as(u21, b) + 0x2d0,
            else => b,
        };
        var buf: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(point, &buf);
        try out.writer.writeAll(buf[0..len]);
    }
    return out.written();
}
