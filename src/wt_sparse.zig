//! Full-index sparse checkout. The on-disk patterns and the skip bits are
//! private to the current worktree, including when the object store is bare.
const std = @import("std");
const ci = @import("cmd_index.zig");
const State = ci.State;
const wt = @import("worktree.zig");
const co = @import("cmd_checkout.zig");
const files = @import("cmd_wt.zig");
const config = @import("cmd_config.zig");
const index = @import("index.zig");
const fmt = @import("checkout_branch.zig").fmt;
const eq = wt.eq;
const starts = wt.starts;
const mem = std.mem;
const path = std.fs.path;
const cwd = std.Io.Dir.cwd;
const Str = []const u8;
const initial = "/*\n!/*/\n";
fn enabled(s: *State) bool {
    return ci.enabled(s.cfg.get("core", "sparsecheckout"), false);
}
fn read(s: *State) !?Str {
    return s.repo.dir.readFileAlloc(s.ctx.io, "info/sparse-checkout", s.ctx.gpa, .unlimited) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
}
pub const Rules = struct {
    data: Str,
    glob: @import("ignore.zig").Glob,
    fn init(s: *State, data: Str) Rules {
        return .{ .data = data, .glob = .{ .allocator = s.ctx.gpa, .fold = ci.enabled(s.cfg.get("core", "ignorecase"), false) } };
    }
    pub fn load(s: *State) !?Rules {
        if (!enabled(s)) return null;
        return init(s, try read(s) orelse return null);
    }
    pub fn includes(r: *Rules, name: Str) !bool {
        var selected = false;
        var it = mem.tokenizeAny(u8, r.data, "\r\n");
        while (it.next()) |line| {
            if (line[0] == '#') continue;
            const neg = line[0] == '!';
            const body = line[@intFromBool(neg)..];
            const dir = mem.endsWith(u8, body, "/");
            const raw = mem.trimEnd(u8, body, "/");
            const anchored = mem.indexOfScalar(u8, raw, '/') != null;
            const pat = mem.trimStart(u8, raw, "/");
            if (pat.len == 0) continue;
            var part = if (dir) path.dirname(name) else name;
            while (part) |p| : (part = path.dirname(p)) {
                if (try r.glob.glob(pat, if (anchored) p else path.basename(p))) {
                    selected = !neg;
                    break;
                }
            }
        }
        return selected;
    }
};
pub fn copy(s: *State, admin: Str) !?Rules {
    const rules = try Rules.load(s) orelse return null;
    try cwd().createDir(s.ctx.io, fmt(s, "{s}/info", .{admin}), .default_dir);
    try files.write(s, fmt(s, "{s}/info/sparse-checkout", .{admin}), rules.data);
    return rules;
}
fn decode(s: *State, data: Str) !?wt.Names {
    var dirs: wt.Names = .empty;
    var it = mem.tokenizeAny(u8, data, "\r\n");
    while (it.next()) |line| {
        if (eq(line, "/*") or eq(line, "!/*/") or starts(line, "#")) continue;
        if (starts(line, "!/") and mem.endsWith(u8, line, "/*/")) continue;
        if (!starts(line, "/") or !mem.endsWith(u8, line, "/") or line.len < 3) return null;
        const name = line[1 .. line.len - 1];
        if (mem.indexOf(u8, data, fmt(s, "!/{s}/*/\n", .{name})) != null) continue;
        var unescaped: std.ArrayList(u8) = .empty;
        var escape = false;
        for (name) |ch| {
            if (!escape and ch == '\\') {
                escape = true;
                continue;
            }
            if (!escape and mem.indexOfScalar(u8, "*?[", ch) != null) return null;
            try unescaped.append(s.ctx.gpa, ch);
            escape = false;
        }
        try dirs.append(s.ctx.gpa, unescaped.items);
    }
    mem.sort(Str, dirs.items, {}, wt.less);
    return dirs;
}
fn escapeDirectory(s: *State, name: Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    for (name) |ch| {
        if (mem.indexOfScalar(u8, "*?[\\", ch) != null) try out.append(s.ctx.gpa, '\\');
        try out.append(s.ctx.gpa, ch);
    }
    return out.items;
}
fn encode(s: *State, dirs: []Str) !Str {
    const a = s.ctx.gpa;
    mem.sort(Str, dirs, {}, wt.less);
    var selected: std.StringHashMapUnmanaged(void) = .empty;
    var parents: std.StringHashMapUnmanaged(void) = .empty;
    var sorted: wt.Names = .empty;
    outer: for (dirs) |name| {
        if (name.len == 0 or selected.contains(name)) continue;
        var dir = path.dirname(name);
        while (dir) |d| : (dir = path.dirname(d)) if (selected.contains(d)) continue :outer;
        try selected.put(a, name, {});
        dir = path.dirname(name);
        while (dir) |d| : (dir = path.dirname(d)) {
            if ((try parents.getOrPut(a, d)).found_existing) break;
            try sorted.append(a, d);
        }
    }
    mem.sort(Str, sorted.items, {}, wt.less);
    var buf: std.Io.Writer.Allocating = .init(a);
    const out = &buf.writer;
    try out.writeAll(initial);
    for (sorted.items) |d| {
        const p = try escapeDirectory(s, d);
        try out.print("/{s}/\n!/{s}/*/\n", .{ p, p });
    }
    for (dirs) |d| if (selected.remove(d)) try out.print("/{s}/\n", .{try escapeDirectory(s, d)});
    return buf.written();
}
fn lock(s: *State, file: Str) !index.Lock {
    const tmp = fmt(s, "{s}.lock", .{file});
    return index.Lock.acquire(s.ctx.io, tmp, file) catch return ci.lockFailed(s, tmp);
}
fn flag(v: bool) Str {
    return if (v) "true" else "false";
}
pub fn run(s: *State, args: []const Str) !void {
    const c = s.ctx;
    const io = c.io;
    const a = c.gpa;
    if (s.repo.common == null and ci.enabled(s.cfg.get("core", "bare"), false)) return s.fatal("this operation must be run in a work tree", .{});
    if (args.len == 0) return s.usage("sparse-checkout");
    const op = args[0];
    const add = eq(op, "add");
    const set = eq(op, "set");
    const disable = eq(op, "disable");
    const reapply = eq(op, "reapply");
    const active = enabled(s);
    const old = try read(s);
    var cone = !active or ci.enabled(s.cfg.get("core", "sparsecheckoutcone"), false);
    if (eq(op, "list")) {
        if (!active) return s.fatal("this worktree is not sparse", .{});
        const data = old orelse return c.err.writeAll("warning: this worktree is not sparse (sparse-checkout file may not exist)\n");
        if (cone and mem.indexOf(u8, data, "/\\*/\n") != null) {
            try c.err.writeAll("warning: your sparse-checkout file may have issues: pattern '/*' is repeated\nwarning: disabling cone pattern matching\n");
            return c.out.writeAll(data);
        }
        if (cone) if (try decode(s, data)) |dirs| {
            for (dirs.items) |d| {
                try ci.quoted(c.out, d, true);
                try c.out.writeByte('\n');
            }
            return;
        };
        return c.out.writeAll(data);
    }
    if (!set and !add and !reapply and !disable and !eq(op, "init")) return s.usage("sparse-checkout");
    if (add and !active) return s.fatal("no sparse-checkout to add to", .{});
    if (reapply and !active) return s.fatal("must be in a sparse-checkout to reapply sparsity patterns", .{});
    var values: wt.Names = .empty;
    var stdin = false;
    var check = true;
    var end = false;
    for (args[1..]) |arg| {
        if (end or !starts(arg, "--")) {
            try values.append(a, arg);
            continue;
        }
        if (eq(arg, "--")) end = true else if (eq(arg, "--cone")) cone = true else if (eq(arg, "--no-cone")) cone = false else if (eq(arg, "--stdin")) stdin = true else if (eq(arg, "--skip-checks")) check = false else if (!eq(arg, "--no-sparse-index")) return s.usage("sparse-checkout");
    }
    if (stdin) {
        var lines = mem.splitScalar(u8, c.readStdin(), '\n');
        while (lines.next()) |line| if (line.len != 0) {
            try values.append(a, if (cone and line[0] == '"') try ci.unquote(a, line) else line);
        };
    }
    if (!cone and check and s.prefix.len > 0 and (add or set)) return s.fatal("please run from the toplevel directory in non-cone mode", .{});
    const idxfile = c.env.get("GIT_INDEX_FILE") orelse fmt(s, "{s}/index", .{s.repo.path});
    var idxlock = try lock(s, idxfile);
    defer idxlock.deinit(io);
    try files.loadIndex(s, idxfile);
    const local = fmt(s, "{s}/config.worktree", .{s.repo.path});
    if (!ci.enabled(s.cfg.get("extensions", "worktreeconfig"), false)) try config.setFile(c, fmt(s, "{s}/config", .{@import("attr.zig").commonPath(s.repo)}), "extensions.worktreeConfig", "true");
    try config.setFile(c, local, "core.sparseCheckout", flag(!disable));
    try config.setFile(c, local, "core.sparseCheckoutCone", flag(!disable and cone));
    if (disable) try config.setFile(c, local, "index.sparse", "false");
    var data = old orelse initial;
    if (cone and check and !stdin and (set or add)) for (values.items) |arg| {
        if (!starts(arg, "/") and s.idx.find(mem.trimEnd(u8, try s.normalize(arg), "/")) != null) return s.fatal("'{s}' is not a directory; to treat it as a directory anyway, rerun with --skip-checks", .{arg});
    };
    if (set or add) {
        var names = if (add and cone) (try decode(s, data) orelse return s.fatal("existing sparse-checkout patterns do not use cone mode", .{})) else wt.Names.empty;
        var buf: std.Io.Writer.Allocating = .init(a);
        if (add and !cone) try buf.writer.writeAll(data);
        for (values.items) |arg| {
            if (cone) {
                if (check and !stdin and starts(arg, "/")) return s.fatal("specify directories rather than patterns (no leading slash)", .{});
                if (check and !stdin and mem.indexOfAny(u8, arg, "*?[]\\") != null) return s.fatal("specify directories rather than patterns.  If your directory really has any of '*?[]\\' in it, pass --skip-checks", .{});
                const name = mem.trimEnd(u8, try s.normalize(mem.trimStart(u8, arg, "/")), "/");

                try names.append(a, name);
            } else {
                if (check and !stdin and s.idx.find(arg) != null) try c.err.print("warning: pass a leading slash before paths such as '{s}' if you want a single file (see NON-CONE PROBLEMS in the git-sparse-checkout manual).\n", .{arg});
                try buf.writer.print("{s}\n", .{arg});
            }
        }
        data = if (cone) try encode(s, names.items) else if (buf.written().len == 0) initial else buf.written();
    }
    try s.repo.dir.createDirPath(io, "info");
    const file = fmt(s, "{s}/info/sparse-checkout", .{s.repo.path});
    var patterns = try lock(s, file);
    defer patterns.deinit(io);
    var rules = Rules.init(s, data);
    var dirty: wt.Names = .empty;
    var unmerged: wt.Names = .empty;
    var remove: wt.Names = .empty;
    var restore: std.ArrayList(*index.Entry) = .empty;
    for (s.idx.entries.items) |*e| {
        if (e.stage != 0) {
            try unmerged.append(a, e.path);
            continue;
        }
        if (e.stat.mode == 0o160000) continue;
        const include = disable or try rules.includes(e.path);
        const skipped = e.flags & index.skip != 0;
        if (include and !skipped) continue;
        const st = try s.stat(e.path, e);
        if (include) {
            if (st == null) try restore.append(a, e);
            e.flags &= ~index.skip;
        } else if (st != null and try s.changed(e.*, st)) {
            try dirty.append(a, e.path);
            e.flags &= ~index.skip;
        } else {
            if (st != null) try remove.append(a, e.path);
            e.flags |= index.skip;
        }
    }
    for ([_]wt.Names{ dirty, unmerged }, [_]Str{ "not up to date", "unmerged" }) |group, why| {
        if (group.items.len == 0) continue;
        try c.err.print("warning: The following paths are {s} and were left despite sparse patterns:\n", .{why});
        for (group.items) |name| try c.err.print("\t{s}\n", .{name});
        try c.err.writeAll("\nAfter fixing the above paths, you may want to run `git sparse-checkout reapply`.\n");
    }
    for (restore.items) |e| {
        try co.materialize(s, e.*, try s.workPath(e.path), false, false);
        try co.refresh(s, e);
    }
    if (!disable and !reapply) try patterns.commit(io, data);
    if (s.idx.version != 0) try idxlock.commit(io, try s.idx.encode(a, s.repo.algo));
    for (remove.items) |name| {
        const full = try s.workPath(name);
        try cwd().deleteFile(io, full);
        var parent = path.dirname(full).?;
        while (parent.len > s.root.len) : (parent = path.dirname(parent).?) cwd().deleteDir(io, parent) catch break;
    }
    if (!disable and cone and try decode(s, data) != null) try cleanIgnored(s, &rules);
}

// Only inspect directories with excluded tracked paths. Never remove an
// untracked sibling, an embedded repository or a modified tracked file.
fn cleanIgnored(s: *State, rules: *Rules) !void {
    const a = s.ctx.gpa;
    var dirs: wt.Names = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (s.idx.entries.items) |e| {
        if (e.flags & index.skip == 0) continue;
        var parent = path.dirname(e.path) orelse continue;
        while (path.dirname(parent)) |up| {
            if (try rules.includes(fmt(s, "{s}/file", .{up}))) break;
            parent = up;
        }
        if ((try seen.getOrPut(a, parent)).found_existing) continue;
        const st = try s.stat(parent, null) orelse continue;
        if (st.mode == 0o040000) try dirs.append(a, parent);
    }
    if (dirs.items.len == 0) return;
    var scan = wt.Scan{ .matcher = try @import("ignore.zig").Matcher.init(s), .paths = dirs.items, .all = true, .ignored = .traditional };
    try scan.run();
    outer: for (dirs.items) |dir| {
        for (scan.files.items) |p| if (wt.below(p, dir)) {
            try s.ctx.err.print("warning: directory '{s}' contains untracked files, but is not in the sparse-checkout cone\n", .{dir});
            continue :outer;
        };
        for (scan.excluded.items) |p| {
            if (!wt.below(p, dir) or mem.endsWith(u8, p, "/")) continue;
            const file = try s.workPath(p);
            try cwd().deleteFile(s.ctx.io, file);
            var parent = path.dirname(file).?;
            while (parent.len > s.root.len + dir.len) : (parent = path.dirname(parent).?) cwd().deleteDir(s.ctx.io, parent) catch break;
        }
    }
}
