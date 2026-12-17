const std = @import("std");
const index = @import("index.zig");
const ci = @import("cmd_index.zig");
const State = ci.State;
const wt = @import("worktree.zig");
const files = @import("cmd_wt.zig");
const ignore = @import("ignore.zig");
const fmt = @import("checkout_branch.zig").fmt;
const Str = []const u8;
const eq = wt.eq;
const starts = wt.starts;
const cwd = std.Io.Dir.cwd;
const path = std.fs.path;
const mem = std.mem;

const Options = struct {
    force: usize = 0,
    dry: bool = false,
    verbose: bool = false,
    skip: bool = false,
    dirs: bool = false,
    quiet: bool = false,
    all: bool = false,
    ignored: bool = false,
    exclude: wt.Names = .empty,
    paths: wt.Names = .empty,
};
pub fn run(s: *State, cmd: Str, args: []const Str) !void {
    const mv = eq(cmd, "mv");
    const c = s.ctx;
    const a = c.gpa;
    if (s.repo.common == null and ci.enabled(s.cfg.get("core", "bare"), false)) return s.fatal("this operation must be run in a work tree", .{});
    var o = Options{};
    var end = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (end or arg.len < 2 or arg[0] != '-') {
            try o.paths.append(a, try s.normalize(arg));
            continue;
        }
        if (eq(arg, "--")) {
            end = true;
            continue;
        }
        if (!mv and starts(arg, "--exclude=")) {
            try o.exclude.append(a, arg[10..]);
            continue;
        }
        const opts = if (eq(arg, "--dry-run")) "n" else if (eq(arg, "--force")) "f" else if (eq(arg, "--quiet")) "q" else if (eq(arg, "--verbose")) "v" else if (eq(arg, "--exclude")) "e" else arg[1..];
        for (opts, 0..) |ch, j| {
            if (mem.indexOfScalar(u8, if (mv) "nkvf" else "ndfqxXe", ch) == null) return s.usage(cmd);
            switch (ch) {
                'f' => o.force += 1,
                'n' => o.dry = true,
                'v' => o.verbose = true,
                'k' => o.skip = true,
                'q' => o.quiet = true,
                'd' => o.dirs = true,
                'x' => o.all = true,
                'X' => o.ignored = true,
                'e' => {
                    if (j + 1 < opts.len) try o.exclude.append(a, opts[j + 1 ..]) else {
                        i += 1;
                        if (i == args.len) return s.usage(cmd);
                        try o.exclude.append(a, args[i]);
                    }
                    break;
                },
                else => unreachable,
            }
        }
    }
    const file = if (c.env.get("GIT_INDEX_FILE")) |v| v else fmt(s, "{s}/index", .{s.repo.path});
    if (mv) {
        const lockpath = fmt(s, "{s}.lock", .{file});
        var lock = index.Lock.acquire(c.io, lockpath, file) catch return ci.lockFailed(s, lockpath);
        defer lock.deinit(c.io);
        try files.loadIndex(s, file);
        return move(s, &o, &lock);
    }
    if (o.all and o.ignored) return s.fatal("-x and -X cannot be used together", .{});
    const require = s.cfg.get("clean", "requireforce");
    if (!o.dry and o.force == 0 and ci.enabled(require, true)) return s.fatal("clean.requireForce {s} true and neither -i, -n, nor -f given; refusing to clean", .{if (require == null) "defaults to" else "set to"});
    try files.loadIndex(s, file);
    var cleaner = Cleaner{ .s = s, .o = &o, .matcher = try ignore.Matcher.init(s) };
    try cleaner.run();
}

const Rename = struct {
    from: Str,
    to: Str,
    disk: bool,
    backup: ?Str = null,
    moved: bool = false,
};
fn sparse(s: *State, name: Str) !void {
    try s.ctx.err.print("The following paths and/or pathspecs matched paths that exist\noutside of your sparse-checkout definition, so will not be\nupdated in the index:\n{s}\n", .{name});
    if (ci.enabled(s.cfg.get("advice", "updatesparsepath"), true)) try s.ctx.err.writeAll("hint: If you intend to update such entries, try one of the following:\nhint: * Use the --sparse option.\nhint: * Disable or modify the sparsity rules.\nhint: Disable this message with \"git config advice.updateSparsePath false\"\n");
    return error.Refused;
}
fn move(s: *State, o: *Options, lock: *index.Lock) !void {
    const c = s.ctx;
    const io = c.io;
    const a = c.gpa;
    if (o.paths.items.len < 2) return s.usage("mv");
    const last = o.paths.pop().?;
    const dest = mem.trimEnd(u8, last, "/");
    const st = try s.stat(dest, null);
    const dir = dest.len == 0 or (st != null and st.?.mode == 0o040000);
    if (!dir and o.paths.items.len > 1) return s.fatal("destination '{s}' is not a directory", .{last});
    var rules = try @import("wt_sparse.zig").Rules.load(s);
    var moves: std.ArrayList(Rename) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (o.paths.items) |arg| {
        const src = mem.trimEnd(u8, arg, "/");
        const current = try s.stat(src, null);
        const folder = current != null and current.?.mode == 0o040000;
        const to = if (dir) if (dest.len == 0) path.basename(src) else fmt(s, "{s}/{s}", .{ dest, path.basename(src) }) else if (folder) dest else last;
        if (o.dry) try c.out.print("Checking rename of '{s}' to '{s}'\n", .{ src, to });
        const entry = s.idx.find(src);
        if (entry != null and entry.?.flags & index.skip != 0 and ci.enabled(s.cfg.get("core", "sparsecheckout"), false)) return sparse(s, src);
        if (rules) |*r| if (!folder and !try r.includes(to)) return sparse(s, to);
        const target = try s.stat(mem.trimEnd(u8, to, "/"), null);
        if (folder and target == null and o.paths.items.len == 1 and entry != null and entry.?.stat.mode == 0o160000) return @import("sub_files.zig").move(s, lock, entry.?.*, to, o.dry, o.verbose);
        const samecase = current != null and target != null and current.?.ino == target.?.ino and std.ascii.eqlIgnoreCase(src, to);
        const why: ?Str = if (current == null) "bad source" else if (eq(src, to) or wt.below(to, src)) "can not move directory into itself" else if (!folder and to.len != dest.len and !dir) "destination directory does not exist" else if (!index.validPath(to, 0o100644)) "invalid path" else if (folder and target != null and !samecase) "destination already exists" else if (folder and !try wt.trackedBelow(s, src)) "source directory is empty" else if (!folder and entry == null) "not under version control" else if (entry != null and entry.?.stage != 0) "conflicted" else if (target != null and !samecase and (o.force == 0 or target.?.mode == 0o040000)) "destination exists" else if (seen.contains(to)) "multiple sources for the same target" else null;
        if (why) |reason| {
            if (o.skip) continue;
            return s.fatal("{s}, source={s}, destination={s}", .{ reason, src, to });
        }
        try seen.put(a, to, {});
        if (target != null and !samecase and o.verbose) try c.err.print("warning: overwriting '{s}'\n", .{to});
        try moves.append(a, .{ .from = src, .to = to, .disk = true, .backup = if (target != null and !samecase) fmt(s, "{s}.zigit-mv.lock", .{try s.workPath(to)}) else null });
        if (folder) for (s.idx.entries.items) |e| {
            if (!wt.below(e.path, src)) continue;
            if (e.flags & index.skip != 0) return sparse(s, e.path);
            if (e.stage != 0 or e.stat.mode == 0o160000) return s.fatal("cannot move '{s}'", .{e.path});
            const child = fmt(s, "{s}{s}", .{ to, e.path[src.len..] });
            if (o.dry) try c.out.print("Checking rename of '{s}' to '{s}'\n", .{ e.path, child });
            try moves.append(a, .{ .from = e.path, .to = child, .disk = false });
        };
    }
    errdefer {
        var i = moves.items.len;
        while (i > 0) {
            i -= 1;
            const m = moves.items[i];
            if (!m.moved) continue;
            const to = s.workPath(m.to) catch continue;
            cwd().rename(to, cwd(), s.workPath(m.from) catch continue, io) catch continue;
            if (m.backup) |b| cwd().rename(b, cwd(), to, io) catch {};
        }
    }
    var skip_children = false;
    for (moves.items) |*m| {
        if (o.dry or o.verbose) try c.out.print("Renaming {s} to {s}\n", .{ m.from, m.to });
        if (o.dry) continue;
        if (m.disk) {
            skip_children = false;
            const from = try s.workPath(m.from);
            const to = try s.workPath(m.to);
            if (m.backup) |b| try cwd().renamePreserve(to, cwd(), b, io);
            cwd().rename(from, cwd(), to, io) catch |e| {
                if (m.backup) |b| try cwd().rename(b, cwd(), to, io);
                if (o.skip) {
                    skip_children = true;
                    continue;
                }
                return s.fatal("renaming '{s}' failed: {s}", .{ m.from, if (e == error.FileNotFound) "No such file or directory" else @errorName(e) });
            };
            m.moved = true;
        }
        if (skip_children) continue;
        var item = (s.idx.find(m.from) orelse continue).*;
        _ = s.idx.remove(m.from);
        item.path = m.to;
        const now = try wt.stat(s, &item);
        if (now != null and !try s.changed(item, now)) item.stat = now.? else item.stat.size = 0;
        try s.idx.put(a, item);
        s.dirty = true;
    }
    if (s.dirty) try lock.commit(io, try s.idx.encode(a, s.repo.algo));
    for (moves.items) |m| if (m.moved) {
        if (m.backup) |b| cwd().deleteFile(io, b) catch {};
    };
}

const Cleaner = struct {
    s: *State,
    o: *Options,
    matcher: ignore.Matcher,
    names: wt.Names = .empty,
    fn run(self: *Cleaner) !void {
        const s = self.s;
        const o = self.o;
        const base = if (o.paths.items.len == 0) mem.trimEnd(u8, s.prefix, "/") else "";
        _ = try self.walk(base, false, true);
        mem.sort(Str, self.names.items, {}, wt.less);
        for (self.names.items) |name| {
            const file = try s.workPath(mem.trimEnd(u8, name, "/"));
            if (!o.dry) {
                const result = if (name[name.len - 1] == '/') cwd().deleteTree(s.ctx.io, file) else cwd().deleteFile(s.ctx.io, file);
                result catch |e| {
                    try s.ctx.err.print("warning: failed to remove {s}: {s}\n", .{ name, if (e == error.AccessDenied) "Permission denied" else @errorName(e) });
                    s.code = 1;
                    continue;
                };
            }
            if (!o.quiet) {
                try s.ctx.out.writeAll(if (o.dry) "Would remove " else "Removing ");
                const display = if (starts(name, s.prefix)) name[s.prefix.len..] else try path.relative(s.ctx.gpa, s.root, s.ctx.env, s.prefix, name);
                try ci.quoted(s.ctx.out, display, ci.enabled(s.cfg.get("core", "quotepath"), true));
                try s.ctx.out.writeByte('\n');
            }
        }
    }
    fn selected(self: *Cleaner, name: Str) !bool {
        for (self.o.paths.items) |raw| {
            const spec = mem.trimEnd(u8, raw, "/");
            if (eq(spec, name) or wt.below(name, spec) or try self.matcher.glob(spec, name) or (mem.indexOfAny(u8, spec, "*?[") != null and try self.matcher.glob(spec, path.basename(name)))) return true;
        }
        return self.o.paths.items.len == 0;
    }
    fn walk(self: *Cleaner, base: Str, excluded: bool, root: bool) anyerror!bool {
        const s = self.s;
        const o = self.o;
        const io = s.ctx.io;
        const a = s.ctx.gpa;
        const mark = self.names.items.len;
        var complete = !root and !try wt.trackedBelow(s, base) and (excluded == o.ignored or o.all) and try self.selected(base);
        var dir = cwd().openDir(io, try s.workPath(base), .{ .iterate = true, .follow_symlinks = false }) catch |e| {
            if (e != error.AccessDenied) return e;
            if (complete and o.all and !try wt.trackedBelow(s, base)) try self.names.append(a, fmt(s, "{s}/", .{base}));
            return false;
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |item| {
            if (eq(item.name, ".git")) {
                if (root) complete = false;
                continue;
            }
            const name = if (base.len == 0) try a.dupe(u8, item.name) else fmt(s, "{s}/{s}", .{ base, item.name });
            const directory = item.kind == .directory;
            if (s.idx.find(name) != null) {
                complete = false;
                continue;
            }
            const tracked = directory and try wt.trackedBelow(s, name);
            const rule = if (o.all or excluded) null else try self.matcher.one(name, directory);
            var skip = excluded or (rule != null and !rule.?.negative);
            for (o.exclude.items) |pat| {
                const p = mem.trimEnd(u8, pat, "/");
                if (p.len != pat.len and !directory) continue;
                if (try self.matcher.glob(p, if (mem.indexOfScalar(u8, p, '/') != null) name else path.basename(name))) skip = true;
            }
            if (skip and !o.ignored and !tracked) {
                complete = false;
                continue;
            }
            if (directory) {
                if (!tracked and !o.dirs and o.paths.items.len == 0) {
                    complete = false;
                    continue;
                }
                const dot = try s.workPath(fmt(s, "{s}/.git", .{name}));
                if (cwd().statFile(io, dot, .{ .follow_symlinks = false })) |st| {
                    const marker = if (st.kind == .directory) fmt(s, "{s}/HEAD", .{dot}) else dot;
                    const data = cwd().readFileAlloc(io, marker, a, .limited(65536)) catch |e| switch (e) {
                        error.FileNotFound => "",
                        else => "ref: ",
                    };
                    const head = mem.trimEnd(u8, data, "\r\n");
                    const nested = starts(head, "ref:") or starts(head, "gitdir:") or head.len == 40 or head.len == 64 or st.kind == .sym_link;
                    if (nested) {
                        if (o.force >= 2 and !tracked and skip == o.ignored and try self.selected(name)) try self.names.append(a, fmt(s, "{s}/", .{name})) else complete = false;
                        continue;
                    }
                } else |e| if (e == error.AccessDenied) {
                    if (!tracked and skip == o.ignored and try self.selected(name)) {
                        if (!o.dry) cwd().deleteDir(io, try s.workPath(name)) catch {
                            try s.ctx.err.print("warning: failed to remove {s}/: Permission denied\n", .{name});
                            s.code = 1;
                        };
                    }
                    complete = false;
                    continue;
                } else if (e != error.FileNotFound) return e;
                if (!try self.walk(name, skip, false) or tracked) complete = false;
            } else if (skip == o.ignored and try self.selected(name)) try self.names.append(a, name) else complete = false;
        }
        if (complete) {
            self.names.shrinkRetainingCapacity(mark);
            try self.names.append(a, fmt(s, "{s}/", .{base}));
        }
        return complete;
    }
};
