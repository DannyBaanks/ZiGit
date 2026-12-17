//! Follow each selected result line through unchanged intervals in diff
//! scripts. A source is a (commit, path) pair, even across split files.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;
const Args = @import("cmd_hist2.zig").Args;
const ci = @import("cmd_index.zig");
const State = ci.State;
const object = @import("object.zig");
const Oid = object.Oid;
const refs = @import("refs.zig");
const log = @import("log.zig");
const dates = @import("log_date.zig");
const diff = @import("diff.zig");
const output = @import("diff_output.zig");
const merge = @import("merge.zig");
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const fmt = std.fmt.allocPrint;
const Strings = std.ArrayList(Str);
const Ident = @import("commit.zig").Ident;
const Ids = std.ArrayList(Oid);

const Options = struct {
    classic: bool,
    email: bool,
    root: bool,
    blank: bool,
    date: dates.Mode,
    width: usize,
    mark: bool,
    star: bool,
    names: bool = false,
    numbers: bool = false,
    terse: bool = false,
    first: bool = false,
    reverse: bool = false,
    progress: bool = false,
    mode: enum { normal, porcelain, line, incremental } = .normal,
    diff_opts: diff.Options = .{},
    contents: ?Str = null,
    ranges: Strings = .empty,
    ignores: Ids = .empty,
    move: ?usize = null,
    copy: usize = 40,
    copies: usize = 0,

    fn parse(o: *Options, s: *State, args: Args, pos: *Strings) !void {
        const ctx = s.ctx;
        const a = ctx.gpa;
        var files: Strings = .empty;
        for (s.cfg.entries.items) |e| {
            if (std.ascii.eqlIgnoreCase(e.section, "blame") and std.ascii.eqlIgnoreCase(e.key, "ignorerevsfile")) try files.append(a, e.value);
        }
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eq(arg, "--")) {
                try pos.appendSlice(a, args[i + 1 ..]);
                break;
            }
            if (!starts(arg, "-")) {
                try pos.append(a, arg);
                continue;
            }
            if (starts(arg, "--")) {
                const opt = mem.sliceTo(arg, '=');
                if (eq(opt, "--ignore-rev") or eq(opt, "--ignore-revs-file") or eq(opt, "--contents") or eq(opt, "--date") or eq(opt, "--abbrev")) {
                    const v = if (opt.len < arg.len) arg[opt.len + 1 ..] else try next(args, &i);
                    if (eq(opt, "--ignore-rev")) {
                        const id = revision(s, v) catch ctx.die("cannot find revision {s} to ignore", .{v});
                        try o.ignores.append(a, id);
                    } else if (eq(opt, "--ignore-revs-file")) try files.append(a, v) else if (eq(opt, "--contents")) o.contents = v else if (eq(opt, "--date")) o.date = try dateMode(s, v) else o.width = try std.fmt.parseInt(usize, v, 10);
                } else if (eq(arg, "--root")) o.root = true else if (eq(arg, "--reverse")) o.reverse = true else if (eq(arg, "--first-parent")) o.first = true else if (eq(arg, "--no-abbrev")) o.width = 64 else if (eq(arg, "--show-name")) o.names = true else if (eq(arg, "--show-number")) o.numbers = true else if (eq(arg, "--show-email")) o.email = true else if (eq(arg, "--no-show-email")) o.email = false else if (eq(arg, "--porcelain")) o.mode = .porcelain else if (eq(arg, "--line-porcelain")) o.mode = .line else if (eq(arg, "--incremental")) o.mode = .incremental else if (eq(arg, "--progress")) o.progress = true else if (eq(arg, "--no-progress")) o.progress = false else if (eq(arg, "--ignore-all-space")) o.diff_opts.space = .all else if (eq(arg, "--minimal")) o.diff_opts.algorithm = .minimal else return error.Usage;
                continue;
            }
            for (arg[1..], 2..) |ch, j| switch (ch) {
                'b' => o.blank = true,
                'l' => o.width = 64,
                's' => o.terse = true,
                't' => o.date = .raw,
                'c' => o.classic = true,
                'e' => o.email = true,
                'n' => o.numbers = true,
                'f' => o.names = true,
                'w' => o.diff_opts.space = .all,
                'p' => o.mode = .porcelain,
                'M', 'C' => {
                    const cutoff = if (arg.len > j) try std.fmt.parseInt(usize, arg[j..], 10) else 0;
                    if (o.move == null) o.move = 20;
                    if (ch == 'C') {
                        o.copies += 1;
                        if (cutoff != 0) o.copy = cutoff;
                    } else if (cutoff != 0) o.move = cutoff;
                    break;
                },
                'L' => {
                    try o.ranges.append(a, if (arg.len > j) arg[j..] else try next(args, &i));
                    break;
                },
                else => return error.Usage,
            };
        }
        var begin: usize = 0;
        for (files.items, 0..) |file, k| if (file.len == 0) {
            begin = k + 1;
        };
        for (files.items[begin..]) |file| {
            const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, file, a, .unlimited) catch ctx.die("could not open object name list: {s}", .{file});
            var lines = mem.tokenizeScalar(u8, data, '\n');
            while (lines.next()) |line| {
                const name = mem.trim(u8, mem.sliceTo(line, '#'), " \r\t");
                if (name.len == 0) continue;
                const id = Oid.parseHex(s.repo.algo, name) catch ctx.die("invalid object name: {s}", .{name});
                try o.ignores.append(a, refs.peel(s.repo, id, .commit) catch id);
            }
        }
    }
};
fn next(args: Args, i: *usize) !Str {
    i.* += 1;
    if (i.* >= args.len) return error.Usage;
    return args[i.*];
}
fn dateMode(s: *State, name: Str) !dates.Mode {
    if (eq(name, "iso8601")) return .iso;
    return std.meta.stringToEnum(dates.Mode, name) orelse s.ctx.die("unknown date format {s}", .{name});
}
fn revision(s: *State, name: Str) !Oid {
    return refs.peel(s.repo, try refs.resolve(s.repo, if (name.len == 0) "HEAD" else name, null), .commit);
}
const Source = struct {
    mapped: bool = false,
    rec: log.Record,
    path: Str,
    data: Str,
    previous: ?*Source = null,
    boundary: bool = false,
    order: usize = 0,
    display: Str = "",
    date: Str = "",
    queued: bool = false,
};
const Line = struct {
    src: ?*Source,
    number: usize,
    ignored: bool = false,
    unblamable: bool = false,
    fn adjacent(line: Line, other: Line) bool {
        const src = line.src orelse return false;
        const peer = other.src orelse return false;
        return src.rec.oid.eql(peer.rec.oid) and eq(src.path, peer.path) and line.number + 1 == other.number and line.ignored == other.ignored and line.unblamable == other.unblamable;
    }
};
const Engine = struct {
    s: *State,
    opt: Options,
    lines: []Line,
    pending: std.ArrayList(*Source) = .empty,
    stop: ?Oid = null,
    children: std.AutoHashMapUnmanaged(Oid, Ids) = .empty,

    fn source(b: *Engine, rec: log.Record, path: Str, data: Str) !*Source {
        const src = try b.s.ctx.gpa.create(Source);
        src.* = .{ .rec = rec, .path = path, .data = data };
        return src;
    }
    fn queue(b: *Engine, src: *Source) !void {
        if (!src.queued) {
            src.queued = true;
            try b.pending.append(b.s.ctx.gpa, src);
        }
    }
    fn forwards(b: *Engine, tip: Oid) !void {
        var walk = log.Walker{ .repo = b.s.repo };
        try walk.include(tip);
        for (try walk.walk(.{ .first_parent = b.opt.first })) |rec| {
            for (rec.parents, 0..) |p, k| {
                if (k != 0 and b.opt.first) break;
                const entry = try b.children.getOrPut(b.s.ctx.gpa, p);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(b.s.ctx.gpa, rec.oid);
            }
        }
    }
    fn run(b: *Engine) !void {
        var order: usize = 0;
        while (b.pending.items.len > 0) {
            var best: usize = 0;
            for (b.pending.items, 0..) |item, k| {
                const other = b.pending.items[best];
                if (if (b.opt.reverse) item.rec.time < other.rec.time else item.rec.time > other.rec.time) best = k;
            }
            const cur = b.pending.orderedRemove(best);
            cur.order = order;
            order += 1;
            cur.boundary = if (b.stop != null and b.stop.?.eql(cur.rec.oid)) true else !b.opt.reverse and cur.rec.parents.len == 0 and !b.opt.root;
            if (cur.boundary and !b.opt.reverse) continue;
            const parents = if (b.opt.reverse) (b.children.get(cur.rec.oid) orelse continue).items else cur.rec.parents;
            var peers: std.ArrayList(*Source) = .empty;
            const a = b.s.ctx.gpa;
            for (parents, 0..) |id, k| {
                if (b.opt.first and k != 0) break;
                const rec = try log.Record.read(b.s.repo, id);
                const data = try blob(b.s, rec.tree, cur.path);
                if (data) |bytes| {
                    const peer = try b.source(rec, cur.path, bytes);
                    if (cur.previous == null) cur.previous = peer;
                    try peers.append(a, peer);
                    try b.transfer(cur, peer, null, false);
                }
                if (!b.remaining(cur)) break;
                if (data == null or b.opt.copies != 0) try b.otherFiles(cur, rec, data == null, &peers);
            }
            if (!b.remaining(cur)) continue;
            for (b.opt.ignores.items) |id| {
                if (!id.eql(cur.rec.oid)) continue;
                for (peers.items) |peer| if (eq(peer.path, cur.path)) try b.transfer(cur, peer, null, true);
                for (b.lines) |*line| if (line.src == cur) {
                    line.unblamable = true;
                };
                break;
            }
            if (b.opt.move) |threshold| {
                for (peers.items) |peer| {
                    const same = eq(peer.path, cur.path) or peer == cur.previous;
                    if (same or b.opt.copies != 0) try b.transfer(cur, peer, if (same) threshold else b.opt.copy, false);
                }
            }
        }
    }
    fn remaining(b: *Engine, cur: *Source) bool {
        for (b.lines) |line| if (line.src == cur) return true;
        return false;
    }

    fn otherFiles(b: *Engine, cur: *Source, rec: log.Record, missing: bool, peers: *std.ArrayList(*Source)) !void {
        const s = b.s;
        const a = s.ctx.gpa;
        const old = try merge.tree(s, rec.tree);
        const now = if (cur.rec.oid.eql(.{ .algo = s.repo.algo })) s.idx else try merge.tree(s, cur.rec.tree);
        var changes: std.ArrayList(output.Change) = .empty;
        const all = b.opt.copies >= 3 or (b.opt.copies == 2 and missing);
        for (old.entries.items) |e| {
            if (eq(e.path, cur.path) or e.stat.mode == 0o160000) continue;
            const match = now.find(e.path);
            if (!all and match != null and match.?.oid.eql(e.oid)) continue;
            if (missing and match == null) try changes.append(a, .{
                .old = .{ .path = e.path, .oid = e.oid, .mode = e.stat.mode },
                .new = output.File.missing(e.path, s.repo.algo),
            });
            if (b.opt.copies > 0) try peers.append(a, try b.source(rec, e.path, (try s.repo.readObject(&e.oid)).data));
        }
        if (missing and changes.items.len > 0) {
            try changes.append(a, .{ .old = output.File.missing(cur.path, s.repo.algo), .new = output.File.disk(cur.path, 0o100644, s.repo.algo, cur.data) });
            const pairs = try @import("diff_rename.zig").detect(.{ .a = a, .w = s.ctx.out, .repo = s.repo }, s.ctx.err, changes.items, .{ .mode = .rename });
            for (pairs) |*pair| if (pair.move == .rename) {
                const peer = try b.source(rec, pair.old.path, try pair.old.load(s.repo));
                if (cur.previous == null) cur.previous = peer;
                try peers.append(a, peer);
                try b.transfer(cur, peer, null, false);
                break;
            };
        }
    }

    fn transfer(b: *Engine, cur: *Source, peer: *Source, threshold: ?usize, ignore: bool) !void {
        if (eq(cur.data, peer.data) and threshold == null) {
            for (b.lines) |*line| if (line.src == cur) {
                line.src = peer;
            };
            return b.queue(peer);
        }
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const lines = try diff.split(a, cur.data);
        var i: usize = 0;
        while (i < b.lines.len) {
            if (b.lines[i].src != cur) {
                i += 1;
                continue;
            }
            const start = i;
            const first = b.lines[i].number;
            i += 1;
            while (i < b.lines.len and b.lines[i].src == cur and b.lines[i].number == first + i - start) i += 1;
            const offset = if (threshold != null) first else 0;
            const text = if (threshold != null) cur.data[lines[first].ptr - cur.data.ptr ..][0 .. endPos(lines, first + i - start) - endPos(lines, first)] else cur.data;
            const script = try diff.compare(a, peer.data, text, b.opt.diff_opts);
            const mapping = try a.alloc(?usize, script.lines[1].len);
            @memset(mapping, null);
            var pos: [2]usize = .{ 0, 0 };
            for (0..script.edits.len + 1) |k| {
                const edit = if (k == script.edits.len) diff.Edit{ .start = .{ script.lines[0].len, script.lines[1].len }, .end = undefined } else script.edits[k];
                const block = script.lines[1][pos[1]..edit.start[1]];
                if (threshold == null or score(block) >= threshold.?) for (block, 0..) |_, n| {
                    mapping[pos[1] + n] = pos[0] + n;
                };
                if (k == script.edits.len) break;
                if (ignore) for (edit.start[1]..edit.end[1]) |j| {
                    mapping[j] = guess(script, edit, j);
                };
                pos = edit.end;
            }
            for (b.lines[start..if (threshold == null) b.lines.len else i]) |*line| {
                if (line.src != cur) continue;
                if (mapping[line.number - offset]) |n| {
                    line.src = peer;
                    line.number = n;
                    line.ignored = line.ignored or ignore;
                    try b.queue(peer);
                }
            }
            if (threshold == null) break;
        }
    }
};
fn endPos(lines: []const Str, n: usize) usize {
    return if (n == 0) 0 else lines[n - 1].ptr - lines[0].ptr + lines[n - 1].len;
}
fn score(lines: []const Str) usize {
    var total: usize = 0;
    for (lines) |line| for (line) |c| {
        total += @intFromBool(std.ascii.isAlphanumeric(c));
    };
    return total;
}
// Match changed lines in an ignored hunk by shared case-folded byte
// pairs. Resolve ties by proximity to the corresponding source line.
fn guess(script: diff.Script, edit: diff.Edit, j: usize) ?usize {
    const target = script.lines[1][j];
    const expected = edit.start[0] + j - edit.start[1];
    var best: usize = 0;
    var result: ?usize = null;
    for (edit.start[0]..edit.end[0]) |k| {
        const line = script.lines[0][k];
        var count: usize = 0;
        for (0..line.len -| 1) |n| {
            if (std.ascii.indexOfIgnoreCase(target, line[n .. n + 2]) != null) count += 1;
        }
        if (count > best or (count == best and count > 0 and k == expected)) {
            best = count;
            result = k;
        }
    }
    return result;
}
fn blob(s: *State, tree: Oid, path: Str) !?Str {
    const id = refs.treePath(s.repo, tree, path) catch |e| if (e == error.NotFound) return null else return e;
    const obj = try s.repo.readObject(&id);
    return if (obj.kind == .blob) obj.data else null;
}

const Group = struct {
    start: usize,
    end: usize,
    order: usize,
    number: usize,
    fn less(_: void, x: Group, y: Group) bool {
        if (x.order != y.order) return x.order < y.order;
        return x.number < y.number;
    }
};
fn metadata(w: *std.Io.Writer, role: Str, id: Ident) !void {
    const time = mem.sliceTo(id.date, ' ');
    try w.print("{s} {s}\n{s}-mail <{s}>\n{s}-time {s}\n{s}-tz {s}\n", .{ role, id.name, role, id.email, role, time, role, mem.trimStart(u8, id.date[time.len..], " ") });
}
fn filename(w: *std.Io.Writer, src: *Source, quote: bool) !void {
    if (src.previous) |peer| {
        var buf: [64]u8 = undefined;
        try w.print("previous {s} ", .{peer.rec.oid.hex(&buf)});
        try ci.quoted(w, peer.path, quote);
        try w.writeByte('\n');
    }
    try w.writeAll("filename ");
    try ci.quoted(w, src.path, quote);
    try w.writeByte('\n');
}
fn emit(b: *Engine, path: Str, text: []const Str) !void {
    const s = b.s;
    const ctx = s.ctx;
    const a = ctx.gpa;
    const w = ctx.out;
    const opt = b.opt;
    var groups: std.ArrayList(Group) = .empty;
    var paths: std.AutoHashMapUnmanaged(Oid, Str) = .empty;
    var seen: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    const mailmap = try @import("sign_mailmap.zig").Map.load(ctx, s.repo, &s.cfg);
    var authors: usize = 0;
    var names: usize = 0;
    var numbers: usize = 0;
    var final: usize = 0;
    var show_path = opt.names;
    var width = @min(s.repo.algo.hexLen(), @max(4, opt.width) +| 1);
    var count: usize = 0;
    var i: usize = 0;
    while (i < b.lines.len) {
        const src = b.lines[i].src orelse {
            i += 1;
            continue;
        };
        const first = i;
        i += 1;
        while (i < b.lines.len and b.lines[i - 1].adjacent(b.lines[i])) i += 1;
        count += i - first;
        try groups.append(a, .{ .start = first, .end = i, .order = src.order, .number = b.lines[first].number });
        const p = try paths.getOrPut(a, src.rec.oid);
        if (!p.found_existing) p.value_ptr.* = src.path else if (!eq(p.value_ptr.*, src.path)) p.value_ptr.* = "";
        if (!src.mapped) {
            src.rec.author = mailmap.apply(src.rec.author);
            src.rec.committer = mailmap.apply(src.rec.committer);
            src.mapped = true;
        }
        if (opt.mode != .normal) continue;
        if (src.date.len == 0) {
            src.display = if (opt.email) try fmt(a, "<{s}>", .{src.rec.author.email}) else src.rec.author.name;
            src.date = try dates.format(ctx, src.rec.author.date, opt.date);
            var buf: [64]u8 = undefined;
            width = @max(width, @min(s.repo.algo.hexLen(), refs.abbrev(s.repo, src.rec.oid, opt.width, &buf).len + 1));
        }
        show_path = show_path or !eq(path, src.path);
        authors = @max(authors, src.display.len);
        names = @max(names, src.path.len);
        numbers = @max(numbers, std.fmt.count("{d}", .{b.lines[i - 1].number + 1}));
        final = std.fmt.count("{d}", .{i});
    }
    if (opt.progress and count > 0 and ctx.env.get("GIT_PROGRESS_DELAY") != null) try ctx.err.print("Blaming lines: 100% ({d}/{d}), done.\n", .{ count, count });
    if (opt.mode == .incremental) mem.sort(Group, groups.items, {}, Group.less);
    for (groups.items) |g| {
        const src = b.lines[g.start].src.?;
        const rec = src.rec;
        var buf: [64]u8 = undefined;
        const hex = rec.oid.hex(&buf);
        for (g.start..g.end) |k| {
            const line = b.lines[k];
            if (opt.mode != .normal) {
                try w.print("{s} {d} {d}", .{ hex, line.number + 1, k + 1 });
                if (k == g.start) try w.print(" {d}", .{g.end - g.start});
                try w.writeByte('\n');
                const full = opt.mode == .line or !(try seen.getOrPut(a, rec.oid)).found_existing;
                if (full) {
                    try metadata(w, "author", rec.author);
                    try metadata(w, "committer", rec.committer);
                    try w.print("summary {s}\n", .{mem.sliceTo((try log.Message.parse(a, rec.message)).title, '\n')});
                    if (src.boundary) try w.writeAll("boundary\n");
                }
                if (full or opt.mode == .incremental or (k == g.start and paths.get(rec.oid).?.len == 0)) try filename(w, src, ci.enabled(s.cfg.get("core", "quotePath"), true));
                if (opt.mode == .incremental) break;
                try w.writeByte('\t');
            } else if (opt.classic) {
                try w.print("{s}\t({s:>10}\t{s}\t{d})", .{ hex[0..width], src.display, src.date, k + 1 });
            } else {
                if (opt.blank and src.boundary) try w.splatByteAll(' ', width) else {
                    var n = width;
                    if (src.boundary) {
                        try w.writeByte('^');
                        n -= 1;
                    }
                    if (line.unblamable and opt.star) {
                        try w.writeByte('*');
                        n -= 1;
                    }
                    if (line.ignored and opt.mark) {
                        try w.writeByte('?');
                        n -= 1;
                    }
                    try w.writeAll(hex[0..n]);
                }
                if (show_path) try w.print(" {s:<[1]}", .{ src.path, names });
                if (opt.numbers) try w.print(" {d:>[1]}", .{ line.number + 1, numbers });
                if (!opt.terse) try w.print(" ({s:<[1]} {2s}", .{ src.display, authors, src.date });
                try w.print(" {d:>[1]}) ", .{ k + 1, final });
            }
            try w.writeAll(text[k]);
            if (text[k][text[k].len - 1] != '\n') try w.writeByte('\n');
        }
    }
}

pub fn run(s: *State, args: Args, classic: bool) !void {
    const ctx = s.ctx;
    const a = ctx.gpa;
    const cfg = &s.cfg;
    var o = Options{
        .classic = classic,
        .email = ci.enabled(cfg.get("blame", "showEmail"), false),
        .blank = ci.enabled(cfg.get("blame", "blankBoundary"), false),
        .root = ci.enabled(cfg.get("blame", "showRoot"), false),
        .mark = ci.enabled(cfg.get("blame", "markIgnoredLines"), false),
        .star = ci.enabled(cfg.get("blame", "markUnblamableLines"), false),
        .date = try dateMode(s, cfg.get("blame", "date") orelse "iso"),
        .width = std.fmt.parseInt(usize, cfg.get("core", "abbrev") orelse "7", 10) catch 7,
    };
    var pos: Strings = .empty;
    try o.parse(s, args, &pos);
    if (o.progress and o.mode != .normal) ctx.die("--progress can't be used with --incremental or porcelain formats", .{});
    if (o.reverse and o.contents != null) ctx.die("--contents and --reverse do not blend well.", .{});
    if (pos.items.len < 1 or pos.items.len > 2) return error.Usage;
    const explicit = pos.items.len == 2;
    if (explicit and (revision(s, pos.items[1]) catch null) != null and (std.Io.Dir.cwd().access(ctx.io, pos.items[0], .{}) catch null) != null) mem.swap(Str, &pos.items[0], &pos.items[1]);
    const path = try s.normalize(pos.items[pos.items.len - 1]);
    const spec = if (explicit) pos.items[0] else "HEAD";
    const dots = mem.indexOf(u8, spec, "..");
    const exclude = starts(spec, "^");
    const left = if (dots) |k| spec[0..k] else if (exclude) spec[1..] else spec;
    const right = if (dots) |k| spec[k + 2 ..] else if (o.reverse or exclude) "HEAD" else spec;
    const name = if (o.reverse) left else right;
    const id = revision(s, name) catch ctx.die("bad revision '{s}'", .{name});
    var rec = try log.Record.read(s.repo, id);
    const base = try blob(s, rec.tree, path);
    var data = base orelse "";
    if (o.contents != null or (!explicit and !ci.enabled(cfg.get("core", "bare"), false))) {
        const index = if (ctx.env.get("GIT_INDEX_FILE")) |file| try std.Io.Dir.cwd().readFileAlloc(ctx.io, file, a, .unlimited) else try merge.read(s, "index");
        if (index) |contents| s.idx = try @import("index.zig").Index.decode(a, s.repo.algo, contents, ctx.err);
        if (base == null and s.idx.find(path) == null) ctx.die("no such path '{s}' in HEAD", .{path});
        const external = o.contents != null;
        if (o.contents) |file| {
            data = if (eq(file, "-")) ctx.readStdin() else try std.Io.Dir.cwd().readFileAlloc(ctx.io, file, a, .unlimited);
        } else {
            const st = try s.stat(path, null) orelse ctx.die("Cannot lstat '{s}': No such file or directory", .{path});
            data = try @import("convert.zig").clean(s, path, st.mode, try s.content(path, st.mode), .inspect);
        }
        if (base == null or !eq(data, base.?)) {
            const who = Ident{ .name = if (external) "External file (--contents)" else "Not Committed Yet", .email = if (external) "external.file" else "not.committed.yet", .date = try fmt(a, "{d} +0000", .{dates.now(ctx)}) };
            rec.parents = try a.dupe(Oid, &.{id});
            rec.oid = .{ .algo = s.repo.algo };
            rec.author = who;
            rec.committer = who;
            rec.message = try fmt(a, "Version of {s} from {s}", .{ path, o.contents orelse path });
        }
    } else if (base == null) ctx.die("no such path {s} in {s}", .{ path, name });
    const text = try diff.split(a, data);
    const keep = try @import("hist2_ranges.zig").select(ctx, path, text, o.ranges.items);
    var b = Engine{ .s = s, .opt = o, .lines = try a.alloc(Line, text.len) };
    if (o.reverse) {
        b.stop = id;
        try b.forwards(try revision(s, right));
    } else if (dots != null or exclude) b.stop = try revision(s, left);
    const initial = try b.source(rec, path, data);
    for (b.lines, keep, 0..) |*line, selected, n| line.* = .{ .src = if (selected) initial else null, .number = n };
    if (b.remaining(initial)) try b.queue(initial);
    try b.run();
    try emit(&b, path, text);
}
