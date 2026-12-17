const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const o = @import("object.zig");
const tr = @import("transport.zig");
const fmt = tr.fmt;
const eq = tr.eq;
const starts = tr.starts;
const refs = @import("refs.zig");
const attr = @import("attr.zig");
const ci = @import("cmd_index.zig");
const log = @import("log.zig");
const zip = @import("export_zip.zig");
const Str = []const u8;
const Entry = struct {
    path: Str,
    mode: u32,
    oid: o.Oid,
    tracked: ?Str = null,
    data: Str = "",
};
const Spec = struct {
    raw: Str,
    pattern: Str,
    exclude: bool,
    glob: bool,
    matched: bool = false,
};
const Archive = struct {
    s: *ci.State,
    prefix: Str = "",
    entries: std.ArrayList(Entry) = .empty,
    specs: std.ArrayList(Spec) = .empty,
    matcher: @import("ignore.zig").Glob,
    all: bool = true,

    fn match(self: *Archive, path: Str) !bool {
        var include = self.all;
        var exclude = false;
        for (self.specs.items) |*spec| {
            var part = path;
            while (true) {
                const pat = spec.pattern;
                if (pat.len == 0 or try self.matcher.glob(pat, part) or
                    (!spec.glob and mem.indexOfAny(u8, pat, "*?[") != null and try self.matcher.glob(try mem.replaceOwned(u8, self.s.ctx.gpa, pat, "/", "\x00"), try mem.replaceOwned(u8, self.s.ctx.gpa, part, "/", "\x00"))))
                {
                    spec.matched = true;
                    if (spec.exclude) exclude = true else include = true;
                    break;
                }
                part = part[0 .. mem.lastIndexOfScalar(u8, part, '/') orelse break];
            }
        }
        return include and !exclude;
    }

    fn walk(self: *Archive, tree: o.Oid, parent: Str, depth: usize) anyerror!void {
        if (depth > 256) return error.TooDeep;
        const s = self.s;
        const c = s.ctx;
        if (tree.eql(o.hash(tree.algo, .tree, ""))) return;
        const obj = try s.repo.readObject(&tree);
        if (obj.kind != .tree) return error.NotTree;
        var it = @import("tree.zig").iterate(s.repo.algo, obj.data);
        while (try it.next()) |e| {
            const dir = e.isTree() or e.mode == 0o160000;
            const name = fmt(c, "{s}{s}{s}", .{ parent, e.name, if (dir) @as(Str, "/") else "" });
            const selected = try self.match(mem.trimEnd(u8, name, "/"));
            if (!selected and !e.isTree()) continue;
            const full = fmt(c, "{s}{s}", .{ s.prefix, name });
            if ((try attr.lookup(s, full)).get("export-ignore") == .set) continue;
            const at = self.entries.items.len;
            try self.entries.append(c.gpa, .{ .path = fmt(c, "{s}{s}", .{ self.prefix, name }), .mode = if (dir) 0o40000 else e.mode, .oid = e.oid, .tracked = full });
            if (e.isTree()) {
                try self.walk(e.oid, name, depth + 1);
                if (self.entries.items.len == at + 1) _ = self.entries.pop();
            }
        }
    }
};

fn substitute(s: *ci.State, rec: *const log.Record, data: Str, described: *bool) !Str {
    var cmd = @import("cmd_log.zig").Command{ .ctx = s.ctx, .store = .{ .repo = s.repo }, .walker = .{ .repo = s.repo }, .list = false, .format = .custom, .cfg = s.cfg };
    cmd.head = try cmd.store.follow("HEAD");
    cmd.width = @import("pack_store.zig").autoWidth(s.repo);
    var out: Io.Writer.Allocating = .init(s.ctx.gpa);
    var rest = data;
    while (mem.indexOf(u8, rest, "$Format:")) |start| {
        const end = mem.indexOfScalarPos(u8, rest, start + 8, '$') orelse break;
        try out.writer.writeAll(rest[0..start]);
        cmd.template = rest[start + 8 .. end];
        if (!described.*) if (mem.indexOf(u8, cmd.template, "%(describe)")) |at| {
            described.* = true;
            const names = @import("history_names.zig");
            const opt = names.Opt{ .allow_empty = true };
            var sub = s.ctx.*;
            var result: Io.Writer.Allocating = .init(sub.gpa);
            sub.out = &result.writer;
            try names.describe(&sub, &cmd.store, opt, try names.candidates(&cmd.store, opt, false), rec.oid);
            const tail = cmd.template[at + 11 ..];
            cmd.template = cmd.template[0..at];
            try out.writer.writeAll(try cmd.expand(rec));
            try out.writer.writeAll(mem.trimEnd(u8, result.written(), "\n"));
            cmd.template = tail;
        };
        try out.writer.writeAll(try cmd.expand(rec));
        rest = rest[end + 1 ..];
    }
    try out.writer.writeAll(rest);
    return out.written();
}

fn timestamp(value: Str) !u64 {
    if (starts(value, "@")) return std.fmt.parseInt(u64, mem.sliceTo(value[1..], ' '), 10);
    var text = mem.trimEnd(u8, value, "Z");
    var offset: i64 = 0;
    if (text.len >= 20 and mem.indexOfScalar(u8, "+-", text[text.len - 5]) != null) {
        offset = try @import("log_date.zig").offset(text[text.len - 5 ..]);
        text = text[0 .. text.len - 5];
    }
    const secs: i64 = @intCast(try @import("refs_date.zig").parse(text));
    return std.math.cast(u64, secs - offset) orelse error.BadDate;
}

fn virtual(c: *Ctx, value: Str) !Entry {
    var end: usize = 0;
    if (starts(value, "\"")) {
        end = 1;
        while (end < value.len) : (end += 1) {
            if (value[end] == '"') {
                end += 1;
                break;
            }
            if (value[end] == '\\') end += 1;
        }
    } else end = mem.indexOfScalar(u8, value, ':') orelse value.len;
    if (end >= value.len or value[end] != ':') c.die("missing colon: '{s}'", .{value});
    const name = try ci.unquote(c.gpa, value[0..end]);
    return .{ .path = name, .mode = 0o100644, .data = value[end + 1 ..], .oid = undefined };
}

fn remoteRepo(c: *Ctx, name: Str) !Repo {
    var fail: @import("repo.zig").OpenFailure = .{};
    var local: ?Repo = @import("repo.zig").open(c.io, c.gpa, c.env, &fail) catch null;
    const cfg = try @import("cmd_config.zig").read(c, if (local) |*r| r else null);
    const url = cfg.get(fmt(c, "remote.{s}", .{name}), "url") orelse name;
    const path = try @import("cmd_transport.zig").localPath(c, url);
    if (eq(path, ".") and local != null) return local.?;
    return tr.open(c, fmt(c, "{s}/.git", .{path})) catch tr.open(c, path);
}

pub fn run(c: *Ctx, args: []const [:0]const u8) !void {
    var output: ?Str = null;
    var format: ?Str = null;
    var remote: ?Str = null;
    var prefix: Str = "";
    var time: ?u64 = null;
    var work = false;
    var verbose = false;
    var list = false;
    var level: ?u8 = null;
    var extra: std.ArrayList(Entry) = .empty;
    var words: std.ArrayList(Str) = .empty;
    var options = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!options or !starts(arg, "-")) {
            try words.append(c.gpa, arg);
        } else if (eq(arg, "--")) {
            options = false;
        } else if (eq(arg, "--list") or eq(arg, "-l")) {
            list = true;
        } else if (eq(arg, "--verbose") or eq(arg, "-v")) {
            verbose = true;
        } else if (eq(arg, "--worktree-attributes")) {
            work = true;
        } else if (arg.len == 2 and std.ascii.isDigit(arg[1])) level = arg[1] - '0' else {
            const split = mem.indexOfScalar(u8, arg, '=');
            const key = arg[0 .. split orelse arg.len];
            const val: Str = if (split) |at| arg[at + 1 ..] else blk: {
                i += 1;
                if (i == args.len) return error.Usage;
                break :blk args[i];
            };
            if (eq(key, "-o") or eq(key, "--output")) {
                output = val;
            } else if (eq(key, "--format")) {
                format = val;
            } else if (eq(key, "--prefix")) {
                prefix = val;
            } else if (eq(key, "--remote")) {
                remote = val;
            } else if (eq(key, "--mtime")) time = timestamp(val) catch c.die("Not a valid timestamp: {s}", .{val}) else if (eq(key, "--add-virtual-file")) {
                try extra.append(c.gpa, try virtual(c, val));
            } else if (eq(key, "--add-file")) {
                const st = Io.Dir.cwd().statFile(c.io, val, .{}) catch c.die("File not found: {s}", .{val});
                if (st.kind != .file) c.die("Not a regular file: {s}", .{val});
                const data = try Io.Dir.cwd().readFileAlloc(c.io, val, c.gpa, .unlimited);
                try extra.append(c.gpa, .{ .path = fmt(c, "{s}{s}", .{ prefix, std.fs.path.basename(val) }), .mode = if (@import("repo.zig").modeOf(st.permissions) & 0o100 != 0) 0o100755 else 0o100644, .data = data, .oid = undefined });
            } else return error.Usage;
        }
    }
    if (list) return c.out.writeAll("tar\ntgz\ntar.gz\nzip\n");
    if (words.items.len == 0) return error.Usage;
    const file = output orelse "";
    const kind = format orelse if (mem.endsWith(u8, file, ".zip")) @as(Str, "zip") else if (mem.endsWith(u8, file, ".tgz") or mem.endsWith(u8, file, ".tar.gz")) @as(Str, "tgz") else "tar";
    const gz = eq(kind, "tgz") or eq(kind, "tar.gz");
    const zipped = eq(kind, "zip");
    if (!zipped and !gz and !eq(kind, "tar")) c.die("Unknown archive format '{s}'", .{kind});
    if (eq(kind, "tar") and level != null) c.die("Argument not supported for format 'tar': -{d}", .{level.?});
    var r = if (remote) |name| try remoteRepo(c, name) else c.openRepo();
    var s = try ci.initState(c, &r, try std.process.currentPathAlloc(c.io, c.gpa));
    s.cfg = try @import("cmd_config.zig").read(c, &r);
    const rev = words.items[0];
    if (remote != null) {
        s.prefix = "";
        var store = refs.Store{ .repo = &r };
        if (work or extra.items.len > 0) return error.UnsupportedRemoteOption;
        if (!ci.enabled(s.cfg.get("uploadArchive", "allowUnreachable"), false) and store.lookup(mem.sliceTo(rev, ':')) == null) c.die("no such ref: {s}", .{rev});
        if (!ci.enabled(s.cfg.get(fmt(c, "tar.{s}", .{kind}), "remote"), true)) return error.DisabledFormat;
    }
    const raw = refs.resolve(&r, rev, c.err) catch c.die("not a valid object name: {s}", .{rev});
    const empty = raw.eql(o.hash(r.algo, .tree, ""));
    const id = if (empty) raw else try refs.peel(&r, raw, null);
    const rec: ?log.Record = if (!empty and (try r.readHeader(&id)).kind == .commit) try log.Record.read(&r, id) else null;
    const comment = if (rec != null) tr.hex(c, id) else "";
    const mtime = time orelse if (rec) |record| record.time else @import("log_date.zig").now(c);
    var tree = if (empty) raw else refs.peel(&r, id, .tree) catch c.die("not a tree object: {s}", .{tr.hex(c, id)});
    if (!empty) s.attrs = try attr.Store.init(&s, .normal, if (work) null else tr.hex(c, tree));
    if (s.prefix.len > 0) tree = try refs.treePath(&r, tree, mem.trimEnd(u8, s.prefix, "/"));
    var archive = Archive{ .s = &s, .prefix = prefix, .matcher = .{ .allocator = c.gpa } };
    for (words.items[1..]) |word| {
        const exclude = starts(word, ":!") or starts(word, ":^") or starts(word, ":(exclude)");
        const glob = starts(word, ":(glob)");
        const pattern = if (glob) word[7..] else if (starts(word, ":(exclude)")) word[10..] else if (exclude) word[2..] else word;
        const norm = mem.trimEnd(u8, try s.normalize(pattern), "/");
        const cwd = mem.trimEnd(u8, s.prefix, "/");
        const pat = if (eq(norm, cwd)) "" else if (starts(norm, s.prefix)) norm[s.prefix.len..] else c.die("pathspec '{s}' matches files outside the current directory", .{word});
        if (!exclude) archive.all = false;
        try archive.specs.append(c.gpa, .{ .raw = word, .pattern = pat, .exclude = exclude, .glob = glob });
    }
    if (mem.endsWith(u8, prefix, "/")) try archive.entries.append(c.gpa, .{ .path = fmt(c, "{s}/", .{mem.trimEnd(u8, prefix, "/")}), .mode = 0o40000, .oid = tree });
    try archive.walk(tree, "", 0);
    for (archive.specs.items) |spec| if (!spec.matched and !spec.exclude) c.die("pathspec '{s}' did not match any files", .{spec.raw});
    const tracked = archive.entries.items.len;
    for (extra.items) |*e| e.oid = o.hash(r.algo, .blob, e.data);
    try archive.entries.appendSlice(c.gpa, extra.items);

    var mask: u32 = 2;
    if (s.cfg.get("tar", "umask")) |v| {
        if (eq(v, "user")) {
            if (@import("builtin").os.tag == .linux) {
                mask = @intCast(std.os.linux.syscall1(.umask, 0o777));
                _ = std.os.linux.syscall1(.umask, mask);
            } else mask = 0o022;
        } else mask = try std.fmt.parseInt(u32, v, if (starts(v, "0")) 8 else 10);
    }
    var lock: ?@import("index.zig").Lock = if (output != null) try .acquire(c.io, fmt(c, "{s}.lock", .{file}), file) else null;
    defer if (lock) |*l| l.deinit(c.io);
    var buf: [16384]u8 = undefined;
    var out: Io.File.Writer = undefined;
    const w = if (lock) |*l| blk: {
        out = l.file.writerStreaming(c.io, &buf);
        break :blk &out.interface;
    } else c.out;
    var gzip = zip.Gzip{ .output = w };
    var tar = @import("export_tar.zig").Tar{ .a = c.gpa, .w = if (gz) try gzip.start(level orelse 6) else w, .mask = mask, .time = mtime };
    var z = zip.Zip{
        .w = w,
        .central = .init(c.gpa),
        .time = mtime,
        .dos = if (zipped) zip.dosTime(mtime, @import("export_time.zig").offset(c, mtime)) else 0,
        .level = level orelse 6,
    };
    if (!zipped) try tar.start(comment);
    var described = false;
    // Release each inflation window and payload before loading the next entry.
    var reader = r;
    reader.gpa = std.heap.smp_allocator;
    for (archive.entries.items, 0..) |e, j| {
        if (verbose and j < tracked) try c.err.print("{s}\n", .{e.path});
        var blob: ?o.Object = null;
        defer if (blob) |obj| obj.deinit(reader.gpa);
        var data = e.data;
        var binary: ?bool = null;
        if (e.tracked) |path| if (e.mode != 0o40000) {
            blob = try reader.readObject(&e.oid);
            data = blob.?.data;
            const attrs = try attr.lookup(&s, path);
            const subst = attrs.get("export-subst") == .set;
            binary = switch (attrs.get("diff")) {
                .set => false,
                .unset => true,
                .value => |v| if (s.cfg.get(fmt(c, "diff.{s}", .{v}), "binary")) |b| ci.enabled(b, false) else null,
                else => null,
            };
            if (remote == null) data = try @import("convert.zig").smudge(&s, .{ .oid = e.oid, .path = path, .stat = .{ .mode = e.mode } }, data);
            if (subst and rec != null and e.mode != 0o120000) data = try substitute(&s, &rec.?, data, &described);
        };
        if (zipped) try z.add(e.path, e.mode, data, !(binary orelse (mem.indexOfScalar(u8, data[0..@min(8000, data.len)], 0) != null))) else try tar.add(e.path, tr.hex(c, e.oid), e.mode, data);
    }
    if (zipped) try z.finish(comment) else try tar.finish();
    if (gz) try gzip.finish();
    try w.flush();
    if (lock) |*l| try l.commit(c.io, "");
}
