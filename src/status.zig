//! Build one ordered comparison of HEAD, the index and working files.
// Formatting never re-reads a worktree file or changes the index.
const std = @import("std");
const mem = std.mem;
const ci = @import("cmd_index.zig");
const State = ci.State;
const index = @import("index.zig");
const ignore = @import("ignore.zig");
const refs = @import("refs.zig");
const sm = @import("sub_diff.zig");
const wt = @import("worktree.zig");
const Oid = @import("object.zig").Oid;
const Str = []const u8;
const eq = wt.eq;
const starts = wt.starts;
const Format = enum { long, short, v1, v2 };
const Untracked = enum { no, normal, all };

pub const Options = struct {
    paths: wt.Names = .empty,
    format: Format = .long,
    branch: bool = false,
    nul: bool = false,
    untracked: Untracked = .normal,
    ignored: @FieldType(wt.Scan, "ignored") = .no,
    stash: bool = false,
    counts: bool = true,
    ignore_sub: ?sm.Ignore = null,

    fn mode(s: *State, v: Str) !Untracked {
        return std.meta.stringToEnum(Untracked, v) orelse return s.fatal("Invalid untracked files mode '{s}'", .{v});
    }

    pub fn parse(s: *State, args: []const [:0]const u8) !Options {
        var o: Options = .{ .stash = ci.enabled(s.cfg.get("status", "showstash"), false) };
        if (args.len == 1 and eq(args[0], "-h")) return s.usage("status");
        if (s.cfg.get("status", "showuntrackedfiles")) |v| o.untracked = try mode(s, v);
        var literal = false;
        var explicit = false;
        var branch: ?bool = null;
        for (args) |arg| {
            if (literal or arg.len < 2 or arg[0] != '-') {
                try o.paths.append(s.ctx.gpa, arg);
            } else if (eq(arg, "--")) {
                literal = true;
            } else if (eq(arg, "--long") or eq(arg, "--short") or eq(arg, "--no-short")) {
                o.format = if (eq(arg, "--short")) .short else .long;
                explicit = true;
            } else if (eq(arg, "--branch") or eq(arg, "--no-branch")) {
                branch = eq(arg, "--branch");
            } else if (eq(arg, "--porcelain") or starts(arg, "--porcelain=")) {
                const v = if (arg.len == 11) "1" else arg[12..];
                o.format = if (eq(v, "v2") or eq(v, "2")) .v2 else if (eq(v, "v1") or eq(v, "1")) .v1 else return s.fatal("unsupported porcelain version '{s}'", .{v});
                explicit = true;
            } else if (eq(arg, "--ignored")) {
                o.ignored = .traditional;
            } else if (starts(arg, "--ignored=")) {
                o.ignored = std.meta.stringToEnum(@FieldType(wt.Scan, "ignored"), arg[10..]) orelse return s.fatal("Invalid ignored mode '{s}'", .{arg[10..]});
            } else if (eq(arg, "--untracked-files")) {
                o.untracked = .all;
            } else if (starts(arg, "--untracked-files=")) {
                o.untracked = try mode(s, arg[18..]);
            } else if (eq(arg, "--show-stash") or eq(arg, "--no-show-stash")) {
                o.stash = eq(arg, "--show-stash");
            } else if (eq(arg, "--ahead-behind") or eq(arg, "--no-ahead-behind")) {
                o.counts = eq(arg, "--ahead-behind");
            } else if (eq(arg, "--no-renames") or eq(arg, "--no-column")) {
                continue;
            } else if (eq(arg, "--ignore-submodules") or starts(arg, "--ignore-submodules=")) {
                o.ignore_sub = if (arg.len == 19) .all else std.meta.stringToEnum(sm.Ignore, arg[20..]) orelse return s.usage("status");
                continue;
            } else {
                for (arg[1..], 1..) |c, i| switch (c) {
                    's' => {
                        o.format = .short;
                        explicit = true;
                    },
                    'z' => o.nul = true,
                    'b' => branch = true,
                    'u' => {
                        o.untracked = if (i + 1 == arg.len) .all else try mode(s, arg[i + 1 ..]);
                        break;
                    },
                    else => return s.usage("status"),
                };
            }
        }
        if (!explicit and ci.enabled(s.cfg.get("status", "short"), false)) o.format = .short;
        if (o.nul and o.format == .long and explicit) return s.fatal("options '--long' and '-z' cannot be used together", .{});
        if (o.nul and o.format != .v2) o.format = .v1;
        o.branch = branch orelse (o.format == .short and ci.enabled(s.cfg.get("status", "branch"), false));
        if (o.ignored == .matching and o.untracked == .no) return s.fatal("Unsupported combination of ignored and untracked-files arguments", .{});
        return o;
    }

    pub fn run(o: Options, s: *State, paths: []const Str, stamp: i96) !void {
        var status = Status{ .s = s, .o = o, .head = try wt.Head.read(s), .hints = ci.enabled(s.cfg.get("advice", "statushints"), true) };
        try status.compare(paths, stamp);
        var scan: wt.Scan = .{ .matcher = try ignore.Matcher.init(s), .paths = paths, .all = o.untracked == .all, .ignored = o.ignored };
        if (o.untracked != .no) try scan.run();
        if (o.branch or o.format == .long) try status.header();
        if (o.format == .long) try status.long(&scan);
        if (o.stash) try status.showStash();
        if (o.format == .long) return;
        for (status.changes.items) |*change| {
            if (o.format != .v2 or change.mask == 0) try status.record(change);
        }
        if (o.format == .v2) for (status.changes.items) |*change| {
            if (change.mask != 0) try status.record(change);
        };
        for (scan.files.items) |path| try status.other('?', path);
        for (scan.excluded.items) |path| try status.other('!', path);
    }
};

const Change = struct {
    path: Str,
    x: u8 = '.',
    y: u8 = '.',
    mask: u3 = 0,
    // Ordinary entries use [HEAD,index,-,worktree]. Conflicts use
    // [base,ours,theirs,worktree].
    modes: [4]u32 = @splat(0),
    ids: [3]Oid,
    sub: sm.Dirty = .{},
};

fn diff(a: u32, b: u32) u8 {
    return if ((a & 0o170000) == (b & 0o170000)) 'M' else 'T';
}

const conflicts = [_]Str{ "..", "DD", "AU", "UD", "UA", "DU", "AA", "UU" };
const conflict_labels = [_]Str{ "", "both deleted:", "added by us:", "deleted by them:", "added by them:", "deleted by us:", "both added:", "both modified:" };

const Status = struct {
    s: *State,
    o: Options,
    head: wt.Head,
    hints: bool,
    changes: std.ArrayList(Change) = .empty,

    fn compare(self: *Status, paths: []const Str, stamp: i96) !void {
        const s = self.s;
        const entries = s.idx.entries.items;
        const tree = self.head.tree.entries.items;
        var i: usize = 0;
        var j: usize = 0;
        while (i < entries.len or j < tree.len) {
            const path = if (j == tree.len or (i < entries.len and mem.lessThan(u8, entries[i].path, tree[j].path))) entries[i].path else tree[j].path;
            const begin = i;
            while (i < entries.len and eq(entries[i].path, path)) i += 1;
            const h = if (j < tree.len and eq(tree[j].path, path)) &tree[j] else null;
            if (h != null) j += 1;
            if (!wt.selected(paths, path)) continue;
            var c: Change = .{ .path = path, .ids = @splat(.{ .algo = s.repo.algo }) };
            if (begin < i and entries[begin].stage != 0) {
                for (entries[begin..i]) |e| {
                    const n = e.stage - 1;
                    c.mask |= @as(u3, 1) << n;
                    c.modes[n] = e.stat.mode;
                    c.ids[n] = e.oid;
                }
                c.x = conflicts[c.mask][0];
                c.y = conflicts[c.mask][1];
                if (try wt.stat(s, &entries[begin])) |st| c.modes[3] = st.mode;
            } else {
                if (h) |e| {
                    c.modes[0] = e.stat.mode;
                    c.ids[0] = e.oid;
                }
                if (begin == i) {
                    c.x = 'D';
                } else {
                    const e = &entries[begin];
                    if (wt.racy(e.stat, stamp)) s.dirty = true;
                    const intent = e.flags & index.intent != 0;
                    if (!intent) {
                        c.modes[1] = e.stat.mode;
                        c.ids[1] = e.oid;
                        if (h == null) c.x = 'A' else if (!wt.same(h.?.*, e.*)) {
                            c.x = diff(c.modes[0], c.modes[1]);
                        }
                    }
                    if (e.flags & (index.assume | index.skip) != 0) {
                        c.modes[3] = e.stat.mode;
                    } else if (try wt.stat(s, e)) |st| {
                        c.modes[3] = st.mode;
                        if (e.stat.mode == 0o160000 and st.mode == 0o040000) {
                            c.modes[3] = 0o160000;
                            const ignore_sub = try sm.mode(s, e.path, self.o.ignore_sub, .none);
                            if (ignore_sub != .all) {
                                if (try @import("scale_gitlink.zig").head(s, e.path)) |id| {
                                    c.sub = try sm.inspect(s, e.path, ignore_sub, self.o.untracked == .no);
                                    c.sub.changed = !id.eql(e.oid);
                                    if (c.sub.changed or c.sub.dirty()) c.y = 'M';
                                }
                            }
                        } else if (e.stat.mode == 0o160000) {
                            c.y = 'T';
                        } else if (intent) {
                            c.y = 'A';
                        } else if (try wt.modified(s, e.*, st, stamp)) {
                            c.y = diff(c.modes[1], st.mode);
                            if (wt.racy(e.stat, stamp) and st.size == e.stat.size and st.mode == e.stat.mode) e.stat.size = 0;
                        } else if (!std.meta.eql(e.stat, st)) {
                            // Stat-only refresh preserves the tree cache.
                            e.stat = st;
                            s.dirty = true;
                        }
                    } else {
                        c.y = 'D';
                        if (intent) {
                            c.modes[0] = e.stat.mode;
                            c.modes[1] = e.stat.mode;
                            c.ids[0] = e.oid;
                            c.ids[1] = e.oid;
                        }
                    }
                }
            }
            if (self.o.ignore_sub == .all and mem.indexOfScalar(u32, &c.modes, 0o160000) != null) continue;
            if (c.x != '.' or c.y != '.') try self.changes.append(s.ctx.gpa, c);
        }
    }

    fn end(self: *Status) u8 {
        return if (self.o.nul) 0 else '\n';
    }

    fn name(self: *Status, path: Str) !void {
        const s = self.s;
        const w = s.ctx.out;
        var display = path;
        if ((self.o.format == .long or self.o.format == .short) and s.prefix.len != 0 and ci.enabled(s.cfg.get("status", "relativepaths"), true)) {
            if (eq(path, s.prefix)) display = "./" else if (starts(path, s.prefix)) {
                display = path[s.prefix.len..];
            } else {
                display = try std.fs.path.relativePosix(s.ctx.gpa, s.root, s.prefix, path);
                if (mem.endsWith(u8, path, "/") and !mem.endsWith(u8, display, "/")) display = try mem.concat(s.ctx.gpa, u8, &.{ display, "/" });
            }
        }
        const high = ci.enabled(s.cfg.get("core", "quotepath"), true);
        if (self.o.nul) {
            try w.writeAll(display);
        } else if ((self.o.format == .short or self.o.format == .v1) and mem.indexOfScalar(u8, display, ' ') != null) {
            var tmp = std.Io.Writer.Allocating.init(s.ctx.gpa);
            try ci.quoted(&tmp.writer, display, high);
            if (tmp.written().len == display.len) try w.print("\"{s}\"", .{display}) else try w.writeAll(tmp.written());
        } else try ci.quoted(w, display, high);
        try w.writeByte(self.end());
    }

    fn record(self: *Status, c: *const Change) !void {
        const w = self.s.ctx.out;
        if (self.o.format == .v2) {
            const code = c.sub.code();
            const sub: Str = if (mem.indexOfScalar(u32, &c.modes, 0o160000) == null) "N..." else &code;
            try w.print("{c} {c}{c} {s} ", .{ @as(u8, if (c.mask == 0) '1' else 'u'), c.x, c.y, sub });
            const n: usize = if (c.mask == 0) 2 else 3;
            for (c.modes[0..n]) |mode| try w.print("{o:0>6} ", .{mode});
            try w.print("{o:0>6} ", .{c.modes[3]});
            var buf: [64]u8 = undefined;
            for (c.ids[0..n]) |id| try w.print("{s} ", .{id.hex(&buf)});
        } else {
            try w.writeByte(if (c.x == '.') ' ' else c.x);
            const y: u8 = if (self.o.format == .short and !c.sub.changed and c.sub.dirty()) (if (c.sub.modified) @as(u8, 'm') else '?') else c.y;
            try w.writeByte(if (y == '.') ' ' else y);
            try w.writeByte(' ');
        }
        try self.name(c.path);
    }

    fn other(self: *Status, token: u8, path: Str) !void {
        const w = self.s.ctx.out;
        if (self.o.format != .v2) try w.writeByte(token);
        try w.writeByte(token);
        try w.writeByte(' ');
        try self.name(path);
    }

    fn header(self: *Status) !void {
        const s = self.s;
        const w = s.ctx.out;
        const ref = self.head.ref;
        const branch = if (starts(ref.name, "refs/heads/")) ref.name[11..] else ref.name;
        const detached = eq(ref.name, "HEAD");
        const oid = ref.value.oid;
        var buf: [64]u8 = undefined;
        if (self.o.format == .v2) {
            try w.print("# branch.oid {s}{c}# branch.head {s}{c}", .{ if (oid) |id| id.hex(&buf) else "(initial)", self.end(), if (detached) "(detached)" else branch, self.end() });
        } else if (self.o.format == .long) {
            if (detached and oid != null) try self.detachedHeader(oid.?) else try w.print("On branch {s}\n", .{branch});
            if (oid == null) try w.writeAll("\nNo commits yet\n\n");
        } else {
            try w.print("## {s}{s}", .{ if (oid == null) "No commits yet on " else "", if (detached) "HEAD (no branch)" else branch });
        }
        if (!detached and oid != null) {
            if (try Tracking.read(s, branch, oid.?, self.o.counts)) |tracking| try tracking.print(self);
        }
        if (self.o.format == .short or self.o.format == .v1) try w.writeByte(self.end());
    }

    fn detachedHeader(self: *Status, current: Oid) !void {
        const s = self.s;
        const log = s.repo.dir.readFileAlloc(s.ctx.io, "logs/HEAD", s.ctx.gpa, .unlimited) catch "";
        const marker = "\tcheckout: moving from ";
        var lines = mem.splitBackwardsScalar(u8, log, '\n');
        while (lines.next()) |line| {
            const pos = mem.indexOf(u8, line, marker) orelse continue;
            const to = mem.indexOfPos(u8, line, pos + marker.len, " to ") orelse continue;
            const dest = line[to + 4 ..];
            const n = s.repo.algo.hexLen();
            if (line.len < 2 * n + 1) continue;
            const origin = Oid.parseHex(s.repo.algo, line[n + 1 ..][0..n]) catch continue;
            var buf: [64]u8 = undefined;
            var label = refs.abbrev(s.repo, origin, 7, &buf);
            var store: refs.Store = .{ .repo = s.repo };
            if (!eq(dest, "HEAD")) {
                if (store.lookup(dest)) |r| {
                    if (r.oid.eql(origin)) label = if (starts(r.name, "refs/tags/")) r.name[10..] else if (starts(r.name, "refs/remotes/")) r.name[13..] else r.name;
                }
            }
            try s.ctx.out.print("HEAD detached {s} {s}\n", .{ if (origin.eql(current)) "at" else "from", label });
            return;
        }
        try s.ctx.out.writeAll("Not currently on any branch.\n");
    }

    fn showStash(self: *Status) !void {
        const s = self.s;
        const log = s.repo.dir.readFileAlloc(s.ctx.io, "logs/refs/stash", s.ctx.gpa, .unlimited) catch return;
        const n = mem.countScalar(u8, log, '\n');
        if (n != 0 and self.o.format == .long) try s.ctx.out.print("Your stash currently has {d} {s}\n", .{ n, if (n == 1) "entry" else "entries" });
        if (n != 0 and self.o.format == .v2) try s.ctx.out.print("# stash {d}{c}", .{ n, self.end() });
    }

    fn long(self: *Status, scan: *wt.Scan) !void {
        const w = self.s.ctx.out;
        const unborn = self.head.ref.value.oid == null;
        const unstage = if (unborn) "  (use \"git rm --cached <file>...\" to unstage)\n" else "  (use \"git restore --staged <file>...\" to unstage)\n";
        var staged = false;
        var unstaged = false;
        var dirty_sub = false;
        var unmerged = false;
        var deleted = false;
        var need_rm = false;
        var need_add = false;
        const merging = if (self.s.repo.dir.access(self.s.ctx.io, "MERGE_HEAD", .{})) true else |_| false;
        for (self.changes.items) |c| {
            if (c.mask != 0) {
                unmerged = true;
                if (c.mask != 1) need_add = true;
                if (c.mask == 1 or c.mask == 3 or c.mask == 5) need_rm = true;
            } else {
                staged = staged or c.x != '.';
                dirty_sub = dirty_sub or c.sub.dirty();
                unstaged = unstaged or c.y != '.';
                deleted = deleted or c.y == 'D';
            }
        }
        if (merging) {
            if (unmerged) {
                try w.writeAll("You have unmerged paths.\n");
                if (self.hints) try w.writeAll("  (fix conflicts and run \"git commit\")\n  (use \"git merge --abort\" to abort the merge)\n");
            } else {
                try w.writeAll("All conflicts fixed but you are still merging.\n");
                if (self.hints) try w.writeAll("  (use \"git commit\" to conclude merge)\n");
            }
            try w.writeByte('\n');
        }
        if (staged) {
            try w.writeAll("Changes to be committed:\n");
            if (self.hints and !merging) try w.writeAll(unstage);
            for (self.changes.items) |c| if (c.mask == 0 and c.x != '.') try self.describe(c.x, c.path);
            try w.writeByte('\n');
        }
        if (unmerged) {
            try w.writeAll("Unmerged paths:\n");
            if (self.hints) {
                if (!merging) try w.writeAll(unstage);
                if (need_rm and need_add) try w.writeAll("  (use \"git add/rm <file>...\" as appropriate to mark resolution)\n") else try w.print("  (use \"git {s} <file>...\" to mark resolution)\n", .{if (need_rm) "rm" else "add"});
            }
            for (self.changes.items) |c| {
                if (c.mask == 0) continue;
                try w.print("\t{s:<17}", .{conflict_labels[c.mask]});
                try self.name(c.path);
            }
            try w.writeByte('\n');
        }
        if (unstaged) {
            try w.writeAll("Changes not staged for commit:\n");
            if (self.hints) {
                try w.print("  (use \"git {s} <file>...\" to update what will be committed)\n", .{if (deleted) "add/rm" else "add"});
                try w.writeAll("  (use \"git restore <file>...\" to discard changes in working directory)\n");
                if (dirty_sub) try w.writeAll("  (commit or discard the untracked or modified content in submodules)\n");
            }
            for (self.changes.items) |c| if (c.mask == 0 and c.y != '.') try self.describe(c.y, try mem.concat(self.s.ctx.gpa, u8, &.{ c.path, try c.sub.suffix(self.s) }));
            try w.writeByte('\n');
        }
        if (self.o.ignore_sub != .all) try sm.summaries(self.s);
        if (scan.files.items.len > 0) {
            try w.writeAll("Untracked files:\n");
            if (self.hints) try w.writeAll("  (use \"git add <file>...\" to include in what will be committed)\n");
            for (scan.files.items) |p| {
                try w.writeByte('\t');
                try self.name(p);
            }
            try w.writeByte('\n');
        }
        if (scan.excluded.items.len > 0) {
            try w.writeAll("Ignored files:\n");
            if (self.hints) try w.writeAll("  (use \"git add -f <file>...\" to include in what will be committed)\n");
            for (scan.excluded.items) |p| {
                try w.writeByte('\t');
                try self.name(p);
            }
            try w.writeByte('\n');
        }
        if (staged) {
            if (self.o.untracked == .no) try w.writeAll(if (self.hints) "Untracked files not listed (use -u option to show untracked files)\n" else "Untracked files not listed\n");
        } else if (unstaged or unmerged) {
            try w.writeAll(if (self.hints) "no changes added to commit (use \"git add\" and/or \"git commit -a\")\n" else "no changes added to commit\n");
        } else if (scan.files.items.len > 0) {
            try w.writeAll(if (self.hints) "nothing added to commit but untracked files present (use \"git add\" to track)\n" else "nothing added to commit but untracked files present\n");
        } else if (unborn) {
            try w.writeAll(if (self.hints) "nothing to commit (create/copy files and use \"git add\" to track)\n" else "nothing to commit\n");
        } else if (self.o.untracked == .no) {
            try w.writeAll(if (self.hints) "nothing to commit (use -u to show untracked files)\n" else "nothing to commit\n");
        } else try w.writeAll("nothing to commit, working tree clean\n");
    }

    fn describe(self: *Status, code: u8, path: Str) !void {
        const label: Str = switch (code) {
            'A' => "new file:",
            'D' => "deleted:",
            'T' => "typechange:",
            else => "modified:",
        };
        try self.s.ctx.out.print("\t{s:<12}", .{label});
        try self.name(path);
    }
};

const Tracking = struct {
    name: Str,
    gone: bool = false,
    different: bool = false,
    ahead: usize = 0,
    behind: usize = 0,

    fn read(s: *State, branch: Str, local: Oid, counts: bool) !?Tracking {
        const a = s.ctx.gpa;
        const section = try mem.concat(a, u8, &.{ "branch.", branch });
        const remote = s.cfg.get(section, "remote") orelse return null;
        const merge = s.cfg.get(section, "merge") orelse return null;
        if (!starts(merge, "refs/heads/")) return null;
        const name = if (eq(remote, ".")) merge[11..] else try mem.concat(a, u8, &.{ remote, "/", merge[11..] });
        const ref = if (eq(remote, ".")) merge else try mem.concat(a, u8, &.{ "refs/remotes/", name });
        var store: refs.Store = .{ .repo = s.repo };
        const other = (try store.follow(ref)).value.oid orelse return .{ .name = name, .gone = true };
        if (local.eql(other)) return .{ .name = name };
        if (!counts) return .{ .name = name, .different = true };
        // Each ancestor contributes once per side, including merge bases.
        const ours = try ancestors(s, local);
        const theirs = try ancestors(s, other);
        var common: usize = 0;
        var keys = ours.keyIterator();
        while (keys.next()) |key| {
            if (theirs.contains(key.*)) common += 1;
        }
        return .{ .name = name, .ahead = ours.count() - common, .behind = theirs.count() - common };
    }

    fn ancestors(s: *State, start: Oid) !std.AutoHashMapUnmanaged(Oid, void) {
        var seen: std.AutoHashMapUnmanaged(Oid, void) = .empty;
        var queue: std.ArrayList(Oid) = .empty;
        const a = s.ctx.gpa;
        try queue.append(a, start);
        while (queue.pop()) |id| {
            if ((try seen.getOrPut(a, id)).found_existing) continue;
            const obj = try s.repo.readObject(&id);
            defer obj.deinit(a);
            var lines = mem.splitScalar(u8, obj.data, '\n');
            _ = lines.next();
            while (lines.next()) |line| {
                if (!starts(line, "parent ")) break;
                try queue.append(a, try Oid.parseHex(s.repo.algo, line[7..]));
            }
        }
        return seen;
    }

    fn print(t: Tracking, status: *Status) !void {
        const w = status.s.ctx.out;
        const a = t.ahead;
        const b = t.behind;
        const hints = status.hints;
        switch (status.o.format) {
            .v2 => {
                try w.print("# branch.upstream {s}{c}", .{ t.name, status.end() });
                if (!t.gone) {
                    if (t.different) try w.print("# branch.ab +? -?{c}", .{status.end()}) else try w.print("# branch.ab +{d} -{d}{c}", .{ a, b, status.end() });
                }
            },
            .short, .v1 => {
                try w.print("...{s}", .{t.name});
                if (t.gone) try w.writeAll(" [gone]") else if (t.different) try w.writeAll(" [different]") else if (a + b != 0) {
                    try w.writeAll(" [");
                    if (a != 0) try w.print("ahead {d}", .{a});
                    if (a != 0 and b != 0) try w.writeAll(", ");
                    if (b != 0) try w.print("behind {d}", .{b});
                    try w.writeByte(']');
                }
            },
            .long => {
                if (t.gone) {
                    try w.print("Your branch is based on '{s}', but the upstream is gone.\n", .{t.name});
                    if (hints) try w.writeAll("  (use \"git branch --unset-upstream\" to fixup)\n");
                } else if (t.different) {
                    try w.print("Your branch and '{s}' refer to different commits.\n", .{t.name});
                    if (hints) try w.writeAll("  (use \"git status --ahead-behind\" for details)\n");
                } else if (a != 0 and b != 0) {
                    try w.print("Your branch and '{s}' have diverged,\nand have {d} and {d} different commits each, respectively.\n", .{ t.name, a, b });
                    if (hints) try w.writeAll("  (use \"git pull\" if you want to integrate the remote branch with yours)\n");
                } else if (a != 0) {
                    try w.print("Your branch is ahead of '{s}' by {d} commit{s}.\n", .{ t.name, a, if (a == 1) "" else "s" });
                    if (hints) try w.writeAll("  (use \"git push\" to publish your local commits)\n");
                } else if (b != 0) {
                    try w.print("Your branch is behind '{s}' by {d} commit{s}, and can be fast-forwarded.\n", .{ t.name, b, if (b == 1) "" else "s" });
                    if (hints) try w.writeAll("  (use \"git pull\" to update your local branch)\n");
                } else try w.print("Your branch is up to date with '{s}'.\n", .{t.name});
                try w.writeByte('\n');
            },
        }
    }
};
