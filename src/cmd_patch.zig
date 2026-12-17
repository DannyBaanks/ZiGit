const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const ci = @import("cmd_index.zig");
const repo = @import("repo.zig");
const patch = @import("patch.zig");
const Match = @import("patch_match.zig").Match;
const Batch = @import("merge_store.zig").Batch;
const index = @import("index.zig");
const object = @import("object.zig");
const convert = @import("convert.zig");
const fmt = @import("checkout_branch.zig").fmt;
const eq = patch.eq;
const starts = patch.starts;
const Str = []const u8;
const Args = []const [:0]const u8;
const cwd = std.Io.Dir.cwd;
pub fn handles(cmd: Str) bool {
    return eq(cmd, "interpret-trailers") or eq(cmd, "am") or eq(cmd, "stripspace") or eq(cmd, "mailinfo") or eq(cmd, "mailsplit") or eq(cmd, "patch-id") or eq(cmd, "apply") or eq(cmd, "format-patch");
}
pub fn run(c: *Ctx, cmd: Str, args: Args) void {
    const code = execute(c, cmd, args) catch |e| switch (e) {
        error.InvalidPatch, error.Reported => c.exit(128),
        error.Usage => c.exit(129),
        else => c.die("{s}: {t}", .{ cmd, e }),
    };
    c.exit(code);
}
const Rule = struct { pattern: Str, include: bool };
const Image = struct { data: Str, mode: u32 };
const Change = struct {
    next: ?Image = null,
    intermediate: ?Str = null,
    empty_base: bool = false,
    stages: ?[3]?Image = null,
    reject: bool = false,
};
const Apply = struct {
    s: *ci.State,
    repository: bool,
    parse: patch.Options = .{},
    stat: @import("patch_stat.zig").Options = .{},
    match: Match,
    rules: std.ArrayList(Rule) = .empty,
    include: bool = true,
    check: bool = false,
    write: bool = true,
    indexed: bool = false,
    cached: bool = false,
    three: bool = false,
    changes: std.StringArrayHashMapUnmanaged(Change) = .empty,
    failed: bool = false,
    partial: bool = false,
    fn selected(a: *Apply, path: Str) !bool {
        if (!starts(path, a.s.prefix)) return false;
        var glob: @import("ignore.zig").Glob = .{ .allocator = a.s.ctx.gpa };
        for (a.rules.items) |r| if (try glob.glob(r.pattern, path)) return r.include;
        return a.include;
    }
    fn fail(a: *Apply, comptime text: Str, args: anytype) !void {
        a.failed = true;
        try a.match.msg("error: " ++ text ++ "\n", args);
    }
    fn checkPath(a: *Apply, path: Str, mode: u32) !void {
        if (!index.validPath(path, mode)) {
            try a.fail("invalid path '{s}'", .{path});
            return error.InvalidPatch;
        }
    }
    fn binary(a: *Apply, f: patch.File, old: Str) !?Str {
        const s = a.s;
        const algo: object.Algo = if (a.repository) s.repo.algo else .sha1;
        const pre = object.Oid.parseHex(algo, f.before) catch {
            try a.match.msg("error: cannot apply binary patch to '{s}' without full index line\n", .{f.old});
            return null;
        };
        const post = object.Oid.parseHex(algo, f.after) catch return null;
        if (!f.create and !object.hash(algo, .blob, old).eql(pre)) {
            var hex: [64]u8 = undefined;
            try a.match.msg("error: the patch applies to '{s}' ({s}), which does not match the current contents.\n", .{ f.old, object.hash(algo, .blob, old).hex(&hex) });
            return null;
        }
        if (f.delete) return "";
        if (a.repository) if (s.repo.readObject(&post)) |obj| {
            if (obj.kind == .blob) return obj.data;
        } else |_| {};
        const block = f.blocks[0] orelse return null;
        const data = if (block.delta) @import("delta.zig").apply(s.ctx.gpa, old, block.data, 256 * 1024 * 1024) catch return null else block.data;
        if (!object.hash(algo, .blob, data).eql(post)) return null;
        return data;
    }
    fn transform(a: *Apply, f: patch.File, old: Str) !?Str {
        return if (f.binary) a.binary(f, old) else a.match.apply(f, old);
    }
    fn merge(a: *Apply, f: patch.File, old: Image, change: *Change) !?Str {
        const s = a.s;
        const base: Str = if (f.create) "" else blk: {
            if (f.before.len < 4 or f.before.len > 64 or std.mem.indexOfNone(u8, f.before, "0123456789abcdefABCDEF") != null) break :blk null;
            const id = s.repo.resolve(f.before) catch break :blk null;
            const blob = s.repo.readObject(&id) catch break :blk null;
            if (blob.kind != .blob) break :blk null;
            break :blk blob.data;
        } orelse {
            try a.match.msg("error: repository lacks the necessary blob to perform 3-way merge.\n", .{});
            return null;
        };
        const theirs = try a.transform(f, base) orelse return null;
        change.intermediate = theirs;
        change.empty_base = f.create;
        const mf = @import("merge_file.zig");
        const result: mf.Result = if (eq(old.data, base) or eq(old.data, theirs)) .{ .data = theirs, .conflicts = 0 } else if (eq(theirs, base)) .{ .data = old.data, .conflicts = 0 } else if (f.binary) .{ .data = old.data, .conflicts = 1 } else try mf.merge(s.ctx.gpa, old.data, base, theirs, .{ .labels = .{ "ours", "base", "theirs" }, .style = mf.style(s.cfg.get("merge", "conflictstyle")) });
        if (result.conflicts != 0) {
            change.stages = .{ if (f.create) null else .{ .mode = old.mode, .data = base }, old, .{ .mode = old.mode, .data = theirs } };
            a.partial = true;
        }
        try a.match.msg("Applied patch to '{s}' {s}.\n", .{ f.path(), if (result.conflicts == 0) "cleanly" else "with conflicts" });
        return result.data;
    }
    fn plan(a: *Apply, f: patch.File, files: []const patch.File) !void {
        const s = a.s;
        const m = &a.match;
        const alloc = s.ctx.gpa;
        const path = f.path();
        if (m.verbose) try m.msg("Checking patch {s}...\n", .{path});
        try a.checkPath(f.old, f.old_mode);
        try a.checkPath(path, f.new_mode);
        for (path, 0..) |ch, i| {
            if (ch != '/') continue;
            const prefix = path[0..i];
            if (a.changes.get(prefix)) |change| {
                if (change.next) |v| if (f.create and v.mode == 0o120000) return error.BeyondLink;
            } else if (s.idx.find(prefix)) |e| if (e.stat.mode == 0o120000) return error.BeyondLink;
        }
        if (a.repository and m.ws != .nowarn) try m.configure(s, path);
        var old: Image = .{ .data = "", .mode = 0o100644 };
        const initial = f.traditional and f.hunks.items.len != 0 and f.hunks.items[0].old == 0 and f.removed == 0;
        const missing = initial and (if (a.indexed) s.idx.find(f.old) == null else try s.stat(f.old, null) == null);
        const add_add = a.three and f.create and s.idx.find(path) != null and !a.changes.contains(path);
        if ((!f.create or add_add) and !missing) {
            if (!f.rename and !f.copy and a.changes.contains(f.old)) {
                old = a.changes.get(f.old).?.next orelse return a.fail("{s}: has been deleted/renamed", .{f.old});
            } else {
                const entry = s.idx.find(f.old);
                if (a.indexed) {
                    if (entry == null or entry.?.stage != 0) return a.fail("{s}: does not exist in index", .{f.old});
                    const e = entry.?;
                    old = .{ .mode = e.stat.mode, .data = (try s.repo.readObject(&e.oid)).data };
                    if (!a.cached) {
                        const st = try s.stat(f.old, e);
                        if (st != null and try s.changed(e.*, st)) return a.fail("{s}: does not match index", .{f.old});
                    }
                } else {
                    const st = try s.stat(f.old, entry) orelse return a.fail("{s}: No such file or directory", .{f.old});
                    if (st.mode == 0o040000) return a.fail("{s}: Is a directory", .{f.old});
                    const raw = try s.content(f.old, st.mode);
                    old = .{ .mode = st.mode, .data = if (a.repository) try convert.clean(s, f.old, st.mode, raw, .inspect) else raw };
                }
                if (f.old_mode != 0 and f.old_mode != old.mode) {
                    if ((old.mode ^ f.old_mode) & 0o170000 != 0) return a.fail("{s}: wrong type", .{f.old});
                    try m.msg("warning: {s} has type {o}, expected {o}\n", .{ f.old, old.mode, f.old_mode });
                }
            }
        }
        if (f.create or f.rename or f.copy) {
            const vacated = for (files) |other| {
                if ((other.delete or other.rename) and eq(other.old, path)) break true;
            } else false;
            if (!vacated and !add_add) {
                if (a.indexed and s.idx.find(path) != null and (!a.cached or s.idx.find(path).?.flags & index.intent == 0)) return a.fail("{s}: already exists in index", .{path});
                if (!a.cached and try s.stat(path, null) != null) return a.fail("{s}: already exists in working directory", .{path});
            }
        }
        var change: Change = .{};
        const mode = if (f.new_mode != 0 and (f.new_mode != f.old_mode or f.create)) f.new_mode else old.mode;
        try a.checkPath(path, mode);
        var data: ?Str = null;
        if (a.three and !f.delete and !(f.rename and f.hunks.items.len == 0)) {
            if (add_add) try m.msg("Performing three-way merge...\n", .{});
            if (!f.create or add_add) data = try a.merge(f, old, &change);
            if (data == null) try m.msg("Falling back to direct application...\n", .{});
        }
        if (data == null) data = try a.transform(f, old.data);
        const bytes = data orelse return a.fail("{s}: patch does not apply", .{f.old});
        if (f.delete and bytes.len != 0) return a.fail("removal patch leaves file contents", .{});
        if (!f.delete) change.next = .{ .data = bytes, .mode = mode };
        if (f.rename or f.delete) {
            if (!a.changes.contains(f.old) or !f.rename) try a.changes.put(alloc, f.old, .{});
        }
        if (!f.delete) try a.changes.put(alloc, path, change);
        if (m.reject) {
            var rejects: usize = 0;
            for (f.hunks.items) |h| {
                if (h.rejected) rejects += 1;
            }
            if (rejects > 0) {
                a.partial = true;
                try m.msg("Applying patch {s} with {d} reject{s}...\n", .{ path, rejects, @import("patch_match.zig").plural(rejects) });
                var buf: std.Io.Writer.Allocating = .init(alloc);
                try buf.writer.print("diff a/{s} b/{s}\t(rejected hunks)\n", .{ f.old, path });
                for (f.hunks.items, 1..) |h, i| {
                    if (h.rejected) {
                        try m.msg("Rejected hunk #{d}.\n", .{i});
                        for (h.raw) |l| try buf.writer.writeAll(l);
                    } else try m.msg("Hunk #{d} applied cleanly.\n", .{i});
                }
                try a.changes.put(alloc, try std.mem.concat(alloc, u8, &.{ path, ".rej" }), .{ .next = .{ .data = buf.written(), .mode = 0o100644 }, .reject = true });
                return;
            }
        }
        if (m.verbose and a.write) try m.msg("Applied patch {s} cleanly.\n", .{path});
    }
    fn put(a: *Apply, path: Str, img: Image, number: u2) !void {
        const s = a.s;
        const oid = try s.repo.writeObject(.blob, img.data);
        try s.idx.put(s.ctx.gpa, .{ .path = path, .stat = .{ .mode = img.mode }, .oid = oid, .stage = number });
    }
    fn stage(a: *Apply, b: *Batch) !void {
        const s = a.s;
        for (a.changes.keys(), a.changes.values()) |path, ch| {
            if (a.indexed and !ch.reject) {
                if (ch.empty_base) _ = try s.repo.writeObject(.blob, "");
                if (ch.intermediate) |data| _ = try s.repo.writeObject(.blob, data);
                _ = s.idx.remove(path);
                if (ch.stages) |stages| {
                    for (stages, 1..) |img, n| if (img) |v| try a.put(path, v, @intCast(n));
                    try a.match.msg("U {s}\n", .{path});
                } else if (ch.next) |v| try a.put(path, v, 0);
            }
            if (a.cached) continue;
            if (ch.next) |image| {
                const e: index.Entry = .{ .path = path, .stat = .{ .mode = image.mode }, .oid = object.hash(if (a.repository) s.repo.algo else .sha1, .blob, image.data) };
                const data = if (a.repository and !ch.reject) try convert.smudge(s, e, image.data) else image.data;
                try b.workBytes(path, data, image.mode, a.indexed and !ch.reject and ch.stages == null);
            } else if (try s.stat(path, null) != null) try b.workBytes(path, null, 0, false);
        }
        // Check the final layout, since another record may remove a parent
        // or all its children in the same patch.
        if (a.indexed) for (a.changes.keys(), a.changes.values()) |path, ch| {
            if (ch.reject or ch.next == null) continue;
            const prefix = try std.mem.concat(s.ctx.gpa, u8, &.{ path, "/" });
            const pos = s.idx.lower(prefix);
            const entries = s.idx.entries.items;
            const child = pos < entries.len and starts(entries[pos].path, prefix);
            const parent = for (path, 0..) |byte, i| {
                if (byte == '/' and s.idx.find(path[0..i]) != null) break true;
            } else false;
            if (parent or child) {
                try a.fail("'{s}' appears as both a file and as a directory", .{path});
                try a.fail("unable to add cache entry for {s}", .{path});
                return error.Reported;
            }
        };
    }
    fn process(a: *Apply, patches: []const patch.File) !u8 {
        const s = a.s;
        const c = s.ctx;
        var files: std.ArrayList(patch.File) = .empty;
        for (patches) |f| {
            if (try a.selected(f.path())) try files.append(c.gpa, f) else if (a.match.verbose) try a.match.msg("Skipped patch '{s}'.\n", .{f.path()});
        }
        var b: Batch = if (a.indexed and a.write) try Batch.begin(s) else .{ .s = s };
        defer b.deinit();
        if (a.indexed and !a.write) {
            const path = c.env.get("GIT_INDEX_FILE") orelse fmt(s, "{s}/index", .{s.repo.path});
            if (cwd().readFileAlloc(c.io, path, c.gpa, .unlimited)) |bytes| s.idx = try index.Index.decode(c.gpa, s.repo.algo, bytes, c.err) else |e| if (e != error.FileNotFound) return e;
        }
        if (a.match.ws != .nowarn) for (files.items) |f| {
            if (a.repository and index.validPath(f.path(), f.new_mode)) try a.match.configure(s, f.path());
            try a.match.whitespace(f);
        };
        if (!a.match.stop() and (a.check or a.write)) {
            for (files.items) |f| a.plan(f, files.items) catch |e| switch (e) {
                error.BeyondLink => try a.fail("affected file '{s}' is beyond a symbolic link", .{f.path()}),
                else => return e,
            };
        }
        if (a.failed and !a.match.reject) return 1;
        if (a.match.stop()) {
            try a.match.summary();
            return 128;
        }
        if (a.write and a.changes.count() != 0) {
            try a.stage(&b);
            try b.finish("", &.{});
            if (a.three and a.partial and !a.cached) try @import("merge2.zig").run(s, "", &.{}, null);
        }
        try a.stat.show(c, files.items, ci.enabled(s.cfg.get("core", "quotepath"), true));
        try a.match.summary();
        return @intFromBool(a.failed or a.partial);
    }
};
pub fn option(args: Args, i: *usize, key: Str) !?Str {
    const arg = args[i.*];
    if (!starts(arg, key)) return null;
    if (arg.len > key.len) {
        if (key.len == 2) return arg[key.len..];
        if (arg[key.len] != '=') return null;
        return arg[key.len + 1 ..];
    }
    i.* += 1;
    if (i.* >= args.len) return error.Usage;
    return args[i.*];
}
fn execute(c: *Ctx, cmd: Str, args: Args) !u8 {
    const dir = try std.process.currentPathAlloc(c.io, c.gpa);
    var failure: repo.OpenFailure = .{};
    var r: ?repo.Repo = repo.open(c.io, c.gpa, c.env, &failure) catch |e| if (e == error.NotARepository) null else return e;
    var s: ci.State = if (r) |*v| try ci.initState(c, v, dir) else .{ .ctx = c, .cfg = .{}, .root = dir, .prefix = "", .repo = undefined };
    if (r) |*v| s.cfg = try @import("cmd_config.zig").effective(c, @import("attr.zig").commonPath(v));
    if (eq(cmd, "interpret-trailers")) return @import("patch_trailers.zig").run(&s, args);
    if (eq(cmd, "stripspace")) return stripspace(&s, args);
    if (eq(cmd, "mailinfo")) return @import("patch_mail.zig").mailinfo(&s, args);
    if (eq(cmd, "mailsplit")) return @import("patch_mail.zig").mailsplit(c, args);
    if (eq(cmd, "patch-id")) return @import("patch_id.zig").run(&s, args, r != null);
    if (eq(cmd, "am")) {
        if (r == null) _ = c.openRepo();
        return @import("patch_am.zig").run(&s, args);
    }
    if (eq(cmd, "format-patch")) {
        if (r == null) _ = c.openRepo();
        return @import("patch_format.zig").run(&s, args);
    }
    var a: Apply = .{ .s = &s, .repository = r != null, .match = .{ .c = c } };
    a.parse.prefix = s.prefix;
    var paths: std.ArrayList(Str) = .empty;
    var i: usize = 0;
    var ws = s.cfg.get("apply", "whitespace");
    if (s.cfg.get("apply", "ignorewhitespace")) |value| a.match.ignore = eq(value, "change");
    var force = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--")) {
            for (args[i + 1 ..]) |name| try paths.append(c.gpa, name);
            break;
        }
        if (eq(arg, "--stat")) {
            a.stat.stat = true;
        } else if (eq(arg, "--numstat")) {
            a.stat.num = true;
        } else if (eq(arg, "--summary")) {
            a.stat.summary = true;
        } else if (eq(arg, "--check")) {
            a.check = true;
        } else if (eq(arg, "--apply")) {
            force = true;
        } else if (eq(arg, "--cached")) {
            a.cached = true;
        } else if (eq(arg, "--index")) {
            a.indexed = true;
        } else if (eq(arg, "--3way") or eq(arg, "-3")) {
            a.three = true;
        } else if (eq(arg, "-R") or eq(arg, "--reverse")) {
            a.parse.reverse = true;
        } else if (eq(arg, "--recount")) {
            a.parse.recount = true;
        } else if (eq(arg, "--allow-empty")) {
            a.parse.empty = true;
        } else if (eq(arg, "-z")) {
            a.stat.nul = true;
        } else if (eq(arg, "--reject")) {
            a.match.reject = true;
        } else if (eq(arg, "--inaccurate-eof")) {
            a.match.inaccurate = true;
        } else if (eq(arg, "--unidiff-zero")) {
            a.match.zero = true;
        } else if (eq(arg, "--no-add")) {
            a.match.no_add = true;
        } else if (eq(arg, "--verbose") or eq(arg, "-v")) {
            a.match.verbose = true;
        } else if (eq(arg, "--quiet") or eq(arg, "-q")) {
            a.match.quiet = true;
        } else if (eq(arg, "--ignore-whitespace") or eq(arg, "--ignore-space-change")) {
            a.match.ignore = true;
        } else if (eq(arg, "--no-ignore-whitespace") or eq(arg, "--no-ignore-space-change")) {
            a.match.ignore = false;
        } else if (eq(arg, "--binary") or eq(arg, "--allow-binary-replacement")) {
            continue;
        } else if (try option(args, &i, "-p")) |n| {
            a.parse.explicit = true;
            a.parse.strip = std.fmt.parseInt(u32, n, 10) catch return error.Usage;
        } else if (try option(args, &i, "-C")) |n| {
            a.match.min = std.fmt.parseInt(u32, n, 10) catch return error.Usage;
        } else if (try option(args, &i, "--whitespace")) |v| {
            ws = v;
        } else if (try option(args, &i, "--directory")) |v| {
            a.parse.dir = v;
        } else if (try option(args, &i, "--include")) |v| {
            a.include = false;
            try a.rules.append(c.gpa, .{ .pattern = v, .include = true });
        } else if (try option(args, &i, "--exclude")) |v| try a.rules.append(c.gpa, .{ .pattern = v, .include = false }) else if (starts(arg, "-") and arg.len > 1) c.usage("git apply [<options>] [<patch>...]") else try paths.append(c.gpa, arg);
    }
    a.indexed = a.indexed or a.cached or a.three;
    if (a.indexed and r == null) c.die("--index outside a repository", .{});
    if (a.match.reject and a.three) {
        try a.fail("options '--reject' and '--3way' cannot be used together", .{});
        return 128;
    }
    if (a.match.reject) a.match.verbose = true;
    a.write = force or !(a.check or a.stat.stat or a.stat.num or a.stat.summary);
    if (ws) |v| {
        a.match.ws = if (eq(v, "strip")) .fix else if (eq(v, "error-all")) .all else std.meta.stringToEnum(@import("patch_match.zig").Whitespace, v) orelse {
            try a.fail("unrecognized whitespace option '{s}'", .{v});
            return 129;
        };
    } else if (!a.write) a.match.ws = .nowarn;
    if (paths.items.len == 0) try paths.append(c.gpa, "-");
    var files: std.ArrayList(patch.File) = .empty;
    for (paths.items) |name| {
        const stdin = eq(name, "-");
        const data = if (stdin) c.readStdin() else cwd().readFileAlloc(c.io, name, c.gpa, .unlimited) catch {
            try a.fail("can't open patch '{s}': No such file or directory", .{name});
            return 128;
        };
        try files.appendSlice(c.gpa, try patch.parse(c, if (stdin) "<stdin>" else name, data, a.parse));
    }
    return a.process(files.items);
}

fn stripspace(s: *ci.State, args: Args) !u8 {
    const c = s.ctx;
    var comment = false;
    var remove = false;
    for (args) |arg| {
        if (eq(arg, "--comment-lines") or eq(arg, "-c")) {
            comment = true;
        } else if (eq(arg, "--strip-comments") or eq(arg, "-s")) {
            remove = true;
        } else c.usage("git stripspace [-s | --strip-comments]");
        if (comment and remove) {
            try c.err.print("error: {s} is incompatible with {s}\n", .{ arg, args[0] });
            return 129;
        }
    }
    const setting = s.cfg.get("core", "commentchar") orelse "#";
    const ch = if (setting.len == 1) setting[0] else '#';
    const raw = c.readStdin();
    if (comment) {
        for (try patch.split(c.gpa, raw)) |line| {
            try c.out.writeByte(ch);
            if (line[0] != '\t' and line[0] != '\n') try c.out.writeByte(' ');
            try c.out.print("{s}\n", .{patch.chomp(line)});
        }
    } else try c.out.writeAll(try @import("cmd_commit.zig").cleanup(c.gpa, raw, if (remove) .strip else .whitespace, ch));
    return 0;
}

// am holds its own batch through commit creation and the ref transaction.
// Try direct application first, falling back to a synthetic ancestor made
// from the patch's preimage IDs when requested.
pub const MailResult = enum { clean, failed, conflict };
pub fn stageMail(b: *Batch, data: Str, subject: Str, three: bool, quiet: bool, opts: patch.Options, match: Match) !MailResult {
    const s = b.s;
    const c = s.ctx;
    const files = patch.parse(c, ".git/rebase-apply/patch", data, opts) catch |err| if (err == error.InvalidPatch) return .failed else return err;
    var a: Apply = .{ .s = s, .repository = true, .indexed = true, .match = match };
    for (files) |f| {
        try a.checkPath(f.path(), f.new_mode);
        try a.checkPath(f.old, f.old_mode);
        try a.match.configure(s, f.path());
        try a.match.whitespace(f);
    }
    if (a.match.stop()) {
        try a.match.summary();
        return .failed;
    }
    a.match.quiet = three;
    for (files) |f| try a.plan(f, files);
    a.match.quiet = false;
    if (!a.failed) {
        try a.stage(b);
        try a.match.summary();
        return .clean;
    }
    if (!three) return .failed;
    if (!quiet) try c.out.writeAll("Using index info to reconstruct a base tree...\n");
    const current = s.idx;
    var ancestor: index.Index = .{ .version = current.version };
    for (files) |f| {
        if (f.create) continue;
        const id = if (f.before.len == 0 and current.find(f.old) != null) current.find(f.old).?.oid else s.repo.resolve(f.before) catch {
            try c.err.print("error: sha1 information is lacking or useless ({s}).\nerror: could not build fake ancestor\n", .{f.old});
            return .failed;
        };
        if (!s.repo.hasObject(&id)) return .failed;
        const mode = if (f.old_mode != 0) f.old_mode else 0o100644;
        try ancestor.put(c.gpa, .{ .path = f.old, .stat = .{ .mode = mode }, .oid = id });
        const e = current.find(f.old);
        if (!quiet and !@import("cmd_checkout.zig").same(e, ancestor.find(f.old))) try c.out.print("{s}\t{s}\n", .{ if (e == null) "A" else "M", f.old });
    }
    s.idx = ancestor;
    _ = try ci.writeTree(s, &.{});
    ancestor = s.idx;
    var theirs: index.Index = .{ .version = current.version };
    try theirs.entries.appendSlice(c.gpa, ancestor.entries.items);
    s.idx = theirs;
    var fallback: Apply = .{ .s = s, .repository = true, .indexed = true, .cached = true, .match = match };
    for (files) |f| try fallback.plan(f, files);
    if (fallback.failed) {
        s.idx = current;
        return .failed;
    }
    try fallback.stage(b);
    _ = try ci.writeTree(s, &.{});
    theirs = s.idx;
    s.idx = current;
    if (!quiet) try c.out.writeAll("Falling back to patching base and 3-way merge...\n");
    var discarded: std.Io.Writer.Allocating = .init(c.gpa);
    const output = c.out;
    defer c.out = output;
    if (quiet) c.out = &discarded.writer;
    const result = try @import("merge.zig").applyWithAutoTree(b, ancestor, current, theirs, .{ "HEAD", "constructed merge base", subject }, false);
    if (result.paths.len != 0) {
        try b.state("rebase-apply/patch-merge-index", try theirs.encode(c.gpa, s.repo.algo));
        return .conflict;
    }
    return .clean;
}
