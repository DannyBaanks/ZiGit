const std = @import("std");
const m = @import("maint.zig");
const o = @import("object.zig");
const tree = @import("tree.zig");
const Id = o.Oid;
const Str = []const u8;
const eq = m.eq;
const starts = m.starts;
const Check = struct {
    g: *m.Graph,
    cfg: @import("config.zig").Config,
    strict: bool = false,
    code: u8 = 0,
    fn report(s: *Check, id: Id, key: Str, msg: Str, warn: bool) !void {
        const level = s.cfg.get("fsck", key) orelse if (warn) "warn" else "error";
        if (std.ascii.eqlIgnoreCase(level, "ignore")) return;
        const warning = std.ascii.eqlIgnoreCase(level, "warn");
        if (!warning) s.code |= 1;
        try s.g.c.err.print("{s} in {t} {x}: {s}: {s}\n", .{ if (warning) "warning" else "error", s.g.nodes.get(id).?.kind.?, id.bytes(), key, msg });
    }
    fn checkTree(s: *Check, id: Id, data: Str) !void {
        const issue = tree.issue(id.algo, data) catch |e| {
            try s.g.c.err.print("error: {s}\n", .{switch (e) {
                error.EmptyName => "empty filename in tree entry",
                error.BadMode => "malformed mode in tree entry",
                else => "too-short tree object",
            }});
            return s.report(id, "badTree", "cannot be parsed as a tree", false);
        };
        if (issue) |key| {
            const msg: Str = switch (key) {
                .duplicateEntries => "contains duplicate file entries",
                .treeNotSorted => "not properly sorted",
                .badFilemode => "contains bad file modes",
                .zeroPaddedFilemode => "contains zero-padded file modes",
                .hasDot => "contains '.'",
                .hasDotdot => "contains '..'",
                .hasDotgit => "contains '.git'",
                .fullPathname => "contains full pathnames",
            };
            return s.report(id, @tagName(key), msg, key == .badFilemode or (!s.strict and key != .treeNotSorted and key != .duplicateEntries));
        }
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(std.heap.smp_allocator);
        var it = tree.iterate(id.algo, data);
        while (try it.next()) |e| {
            if ((try names.getOrPut(std.heap.smp_allocator, e.name)).found_existing) return s.report(id, "duplicateEntries", "contains duplicate file entries", false);
            if (!@import("index.zig").validPath(e.name, 0)) return s.report(id, "hasDotgit", "contains '.git'", !s.strict);
            if (std.mem.allEqual(u8, e.oid.bytes(), 0)) return s.report(id, "nullSha1", "contains entries pointing to null sha1", !s.strict);
            if (s.g.nodes.get(e.oid)) |n| if (n.kind) |kind| {
                if (e.mode != 0o160000 and !eq(@tagName(kind), e.kindName())) {
                    try s.g.c.err.print("error: object {x} is a {t}, not a {s}\n", .{ e.oid.bytes(), kind, e.kindName() });
                    s.code |= 1;
                }
            };
        }
    }
    fn ident(s: *Check, id: Id, data: Str) !void {
        if (std.mem.lastIndexOfScalar(u8, data, '>')) |gt| {
            const date = std.mem.sliceTo(std.mem.trimStart(u8, data[gt + 1 ..], " "), ' ');
            _ = std.fmt.parseInt(u64, date, 10) catch |err| switch (err) {
                error.Overflow => return s.report(id, "badDateOverflow", "invalid author/committer line - date causes integer overflow", false),
                else => 0,
            };
        }
        @import("commit.zig").validateIdent(data) catch {
            const prefix = "invalid author/committer line - ";
            const lt = std.mem.indexOfScalar(u8, data, '<') orelse {
                if (std.mem.indexOfScalar(u8, data, '>') != null) return s.report(id, "badName", prefix ++ "bad name", false);
                return s.report(id, "missingEmail", prefix ++ "missing email", false);
            };
            if (lt == 0 or data[lt - 1] != ' ') return s.report(id, "missingSpaceBeforeEmail", prefix ++ "missing space before email", false);
            if (std.mem.indexOfScalar(u8, data[0..lt], '>') != null) return s.report(id, "badName", prefix ++ "bad name", false);
            const gt = std.mem.indexOfScalarPos(u8, data, lt, '>') orelse return s.report(id, "badEmail", prefix ++ "bad email", false);
            const tail = data[gt + 1 ..];
            if (!starts(tail, " ")) return s.report(id, "missingSpaceBeforeDate", prefix ++ "missing space before date", false);
            const date = std.mem.sliceTo(tail[1..], ' ');
            if (date.len > 1 and date[0] == '0') return s.report(id, "zeroPaddedDate", prefix ++ "zero-padded date", false);
            _ = std.fmt.parseInt(u64, date, 10) catch return s.report(id, "badDate", prefix ++ "bad date", false);
            return s.report(id, "badTimezone", prefix ++ "bad time zone", false);
        };
    }
    fn headers(s: *Check, id: Id, obj: o.Object) !void {
        const end = std.mem.indexOf(u8, obj.data, "\n\n") orelse obj.data.len;
        if (std.mem.indexOfScalar(u8, obj.data[0..end], 0)) |pos| return s.report(id, "nulInHeader", s.g.fmt("unterminated header: NUL at offset {d}", .{pos}), false);
        var it = std.mem.splitScalar(u8, obj.data, '\n');
        const first = it.next().?;
        if (obj.kind == .tag) {
            if (!starts(first, "object ")) return s.report(id, "missingObject", "invalid format - expected 'object' line", false);
            const target = Id.parseHex(id.algo, first[7..]) catch return s.report(id, "badObjectSha1", "invalid 'object' line format - bad sha1", false);
            const typ = it.next() orelse "";
            if (!starts(typ, "type ") or o.Kind.parse(typ[5..]) == null) return s.report(id, "badType", "invalid 'type' value", false);
            if (s.g.nodes.get(target)) |n| if (n.kind) |kind| {
                if (kind != o.Kind.parse(typ[5..])) {
                    try s.g.c.err.print("error: object {x} is a {t}, not a {s}\n", .{ target.bytes(), kind, typ[5..] });
                    s.code |= 1;
                }
            };
            const tag = it.next() orelse "";
            if (!starts(tag, "tag ")) return s.report(id, "missingTag", "invalid format - expected 'tag' line", false);
            if (!@import("refs.zig").valid(tag[4..], true, false)) try s.report(id, "badTagName", "invalid 'tag' name: wrong name format", !s.strict);
            const who = it.next() orelse "";
            if (!starts(who, "tagger ")) return s.report(id, "missingTaggerEntry", "invalid format - expected 'tagger' line", !s.strict);
            return s.ident(id, who[7..]);
        }
        if (!starts(first, "tree ")) return s.report(id, "missingTree", "invalid format - expected 'tree' line", false);
        _ = Id.parseHex(id.algo, first[5..]) catch return s.report(id, "badTreeSha1", "invalid 'tree' line format - bad sha1", false);
        var line = it.next() orelse "";
        while (starts(line, "parent ")) : (line = it.next() orelse "") {
            _ = Id.parseHex(id.algo, line[7..]) catch return s.report(id, "badParentSha1", "invalid 'parent' line format - bad sha1", false);
        }
        if (!starts(line, "author ")) return s.report(id, "missingAuthor", "invalid format - expected 'author' line", false);
        try s.ident(id, line[7..]);
        line = it.next() orelse "";
        if (starts(line, "author ")) return s.report(id, "multipleAuthors", "invalid format - multiple 'author' lines", false);
        if (!starts(line, "committer ")) return s.report(id, "missingCommitter", "invalid format - expected 'committer' line", false);
        try s.ident(id, line[10..]);
        if (std.mem.indexOfScalar(u8, obj.data, 0) != null) try s.report(id, "nulInCommit", "NUL byte in the commit object body", !s.strict);
    }
};
fn less(_: void, a: Id, b: Id) bool {
    return std.mem.lessThan(u8, a.bytes(), b.bytes());
}
fn label(g: *m.Graph, id: Id, names: bool) Str {
    const name = g.nodes.get(id).?.label;
    return if (names and name.len > 0) g.fmt(" ({s})", .{name}) else "";
}
pub fn run(g: *m.Graph, args: []const [:0]const u8) !void {
    const c = g.c;
    var s: Check = .{ .g = g, .cfg = try @import("refs.zig").readConfig(g.r) };
    var show_all = false;
    var dangling = true;
    var logs = true;
    var lost = false;
    var connectivity = false;
    var names = false;
    var tags = false;
    for (args) |arg| {
        if (eq(arg, "--tags")) tags = true else if (eq(arg, "--strict")) s.strict = true else if (eq(arg, "--unreachable")) show_all = true else if (eq(arg, "--no-dangling")) dangling = false else if (eq(arg, "--dangling")) dangling = true else if (eq(arg, "--no-reflogs")) logs = false else if (eq(arg, "--lost-found")) lost = true else if (eq(arg, "--connectivity-only")) connectivity = true else if (eq(arg, "--name-objects")) names = true else if (eq(arg, "--full") or eq(arg, "--no-progress") or eq(arg, "--cache") or eq(arg, "--no-full")) continue else if (starts(arg, "-")) return error.BadOption else try g.mark(try @import("refs.zig").resolve(g.r, arg, null));
    }
    g.names = names;
    g.checking = true;
    try g.inventory();
    if (g.queue.items.len == 0) try g.roots(logs and !lost) else g.has_refs = true;
    s.code |= g.ref_errors;
    const ids = try c.gpa.dupe(Id, g.nodes.keys());
    std.mem.sort(Id, ids, {}, less);
    var reader = g.r.*;
    reader.gpa = std.heap.smp_allocator;
    for (ids) |id| {
        const n = g.nodes.getPtr(id).?;
        if (n.loose == null) continue;
        n.kind = null;
        if (connectivity) {
            if (g.r.readHeader(&id)) |hdr| {
                if (hdr.kind == .blob) {
                    n.kind = .blob;
                    continue;
                }
            } else |_| {}
        }
        const obj = reader.readObject(&id) catch {
            s.code |= 1;
            try c.err.print("error: {x}: object corrupt or missing: .git/{s}\n", .{ id.bytes(), n.loose orelse "objects/pack" });
            continue;
        };
        defer obj.deinit(reader.gpa);
        n.kind = obj.kind;
    }
    for (ids) |id| {
        const n = g.nodes.get(id).?;
        const kind = n.kind orelse continue;
        if (kind == .blob) continue;
        const obj = try reader.readObject(&id);
        defer obj.deinit(reader.gpa);
        if (!connectivity) {
            if (kind == .tree) try s.checkTree(id, obj.data) else try s.headers(id, obj);
        }
        if (tags and kind == .tag) {
            var lines = std.mem.splitScalar(u8, obj.data, '\n');
            const target = lines.next().?;
            const typ = lines.next() orelse "";
            const tag = lines.next() orelse "";
            if (starts(target, "object ") and starts(typ, "type ") and starts(tag, "tag ")) try c.out.print("tagged {s} {s} ({s}) in {x}\n", .{ typ[5..], target[7..], tag[4..], id.bytes() });
        }
        g.edges(id, obj, false) catch {
            s.code |= 1;
        };
    }
    if (g.unborn) |name| try c.err.print("notice: HEAD points to an unborn branch ({s})\n", .{if (starts(name, "refs/heads/")) name[11..] else name});
    if (!g.has_refs) try c.err.writeAll("notice: No default references\n");
    var i: usize = 0;
    while (i < g.queue.items.len) : (i += 1) {
        const id = g.queue.items[i];
        const n = g.nodes.get(id).?;
        if (n.kind == null) {
            s.code |= 2;
            const kind = n.expected orelse .commit;
            if (n.parent) |p| try c.out.print("broken link from  {s:>6} {x}{s}\n              to  {s:>6} {x}{s}\n", .{ @tagName(g.nodes.get(p).?.kind.?), p.bytes(), label(g, p, names), @tagName(kind), id.bytes(), label(g, id, names) });
            try c.out.print("missing {t} {x}{s}\n", .{ kind, id.bytes(), label(g, id, names) });
        } else if (n.kind != .blob) {
            const obj = try reader.readObject(&id);
            defer obj.deinit(reader.gpa);
            g.edges(id, obj, true) catch {
                s.code |= 1;
            };
        }
    }
    for (ids) |id| {
        const n = g.nodes.get(id).?;
        const kind = n.kind orelse continue;
        if (n.live) continue;
        const all = show_all and g.has_refs;
        if (all or (dangling and !n.referenced)) try c.out.print("{s} {t} {x}\n", .{ if (all) "unreachable" else "dangling", kind, id.bytes() });
        if (lost and !n.referenced) {
            const dir: Str = if (kind == .commit) "lost-found/commit" else "lost-found/other";
            try g.r.commonDir().createDirPath(c.io, dir);
            var l = try @import("cmd_maint.zig").lock(g, g.fmt("{s}/{x}", .{ dir, id.bytes() }));
            defer l.deinit(c.io);
            try l.commit(c.io, if (kind == .blob) (try g.r.readObject(&id)).data else g.fmt("{x}\n", .{id.bytes()}));
        }
    }
    if (s.code != 0) c.exit(s.code);
}
