//! Execute configured hooks directly, with both output streams on stderr.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;
const Ctx = @import("main.zig").Ctx;
const ci = @import("cmd_index.zig");
const State = ci.State;
const refs = @import("refs.zig");
const fmt = std.fmt.allocPrint;
const cwd = std.Io.Dir.cwd;
fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}

pub const Options = struct {
    index: ?Str = null,
    author: ?@import("commit.zig").Ident = null,
    no_edit: bool = false,
    stdin: ?Str = null,
    data: ?Str = null,
    required: bool = false,
};
fn locate(s: *State, name: Str) !?Str {
    const a = s.ctx.gpa;
    const base = if (s.cfg.get("core", "hooksPath")) |p| if (mem.startsWith(u8, p, "~/")) try std.fs.path.join(a, &.{ s.ctx.env.get("HOME") orelse ".", p[2..] }) else p else try std.fs.path.join(a, &.{ @import("attr.zig").commonPath(s.repo), "hooks" });
    const file = try std.fs.path.resolve(a, &.{ s.root, base, name });
    const st = cwd().statFile(s.ctx.io, file, .{}) catch return null;
    if (st.kind != .file) return null;
    if (@import("repo.zig").modeOf(st.permissions) & 0o111 == 0) {
        if (refs.boolean(s.cfg.get("advice", "ignoredHook"), true)) try s.ctx.err.print("hint: The '{s}' hook was ignored because it's not set as executable.\nhint: You can disable this warning with `git config advice.ignoredHook false`.\n", .{try relative(s, file)});
        return null;
    }
    return file;
}
fn relative(s: *State, file: Str) !Str {
    return if (mem.startsWith(u8, file, s.root) and file.len > s.root.len and file[s.root.len] == '/') file[s.root.len + 1 ..] else file;
}
pub fn run(s: *State, name: Str, args: []const Str, o: Options) !u8 {
    const c = s.ctx;
    const file = try locate(s, name) orelse {
        if (!o.required) return 0;
        try c.err.print("error: cannot find a hook named {s}\n", .{name});
        return 1;
    };
    var env = try c.env.clone(c.gpa);
    if (eq(s.root, s.repo.path)) try env.put("GIT_DIR", ".");
    const here = try std.process.currentPathAlloc(c.io, c.gpa);
    try env.put("GIT_PREFIX", if (here.len > s.root.len and mem.startsWith(u8, here, s.root)) try fmt(c.gpa, "{s}/", .{here[s.root.len + 1 ..]}) else "");
    if (o.index) |idx| try env.put("GIT_INDEX_FILE", try relative(s, idx));
    if (o.no_edit) try env.put("GIT_EDITOR", ":");
    if (o.author) |author| {
        try env.put("GIT_AUTHOR_NAME", author.name);
        try env.put("GIT_AUTHOR_EMAIL", author.email);
        try env.put("GIT_AUTHOR_DATE", try fmt(c.gpa, "@{s}", .{author.date}));
    }
    const input = if (o.stdin) |p| try cwd().openFile(c.io, p, .{}) else null;
    defer if (input) |f| f.close(c.io);
    const temp = if (o.data) |data| try @import("sign.zig").Temp.init(c, data) else null;
    defer if (temp) |t| t.close();
    const argv = try mem.concat(c.gpa, Str, &.{ &.{file}, args });
    try c.err.flush();
    var child = std.process.spawn(c.io, .{ .argv = argv, .environ_map = &env, .cwd = .{ .path = s.root }, .stdin = if (input) |f| .{ .file = f } else if (temp) |t| .{ .file = t.file } else .ignore, .stdout = if (eq(name, "pre-push")) .inherit else .{ .file = std.Io.File.stderr() } }) catch {
        try c.err.print("error: cannot exec '{s}': No such file or directory\n", .{try relative(s, file)});
        return 1;
    };
    defer child.kill(c.io);
    return switch (try child.wait(c.io)) {
        .exited => |code| code,
        else => 1,
    };
}
pub fn command(c: *Ctx, args: []const [:0]const u8) !void {
    const usage = "git hook run [--ignore-missing] [--to-stdin=<path>] <hook-name> [-- <hook-args>]";
    if (args.len < 2 or !eq(args[0], "run")) c.usage(usage);
    var o = Options{ .required = true };
    var name: ?Str = null;
    var extra: []Str = &.{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const v = args[i];
        if (eq(v, "--")) {
            extra = try c.gpa.alloc(Str, args.len - i - 1);
            @memcpy(extra, args[i + 1 ..]);
            break;
        } else if (eq(v, "--ignore-missing")) o.required = false else if (mem.startsWith(u8, v, "--to-stdin=")) o.stdin = v[11..] else if (eq(v, "--to-stdin")) {
            i += 1;
            if (i == args.len) c.usage(usage);
            o.stdin = args[i];
        } else if (mem.startsWith(u8, v, "-")) {
            try c.err.print("error: unknown option '{s}'\n", .{mem.trimStart(u8, v, "-")});
            c.usage(usage);
        } else if (name == null) name = v else c.usage(usage);
    }
    var r = c.openRepo();
    var s = try ci.initState(c, &r, try std.process.currentPathAlloc(c.io, c.gpa));
    s.cfg = try @import("cmd_config.zig").read(c, &r);
    if (refs.boolean(s.cfg.get("core", "bare"), false)) s.root = r.path;
    c.exit(try run(&s, name orelse c.usage(usage), extra, o));
}
pub fn edit(s: *State, file: Str) !bool {
    const c = s.ctx;
    const editor = c.env.get("GIT_EDITOR") orelse s.cfg.get("core", "editor") orelse return false;
    var child = try std.process.spawn(c.io, .{ .argv = &.{ "/bin/sh", "-c", try fmt(c.gpa, "{s} \"$@\" ", .{editor}), editor, file }, .cwd = .{ .path = s.root }, .environ_map = c.env });
    defer child.kill(c.io);
    const term = try child.wait(c.io);
    return term == .exited and term.exited == 0;
}
pub fn mergeMessage(s: *State, msg: Str, verify: bool) !Str {
    const c = s.ctx;
    if (verify and try run(s, "pre-merge-commit", &.{}, .{ .no_edit = true }) != 0) return error.Refused;
    if (try locate(s, "prepare-commit-msg") == null and (!verify or try locate(s, "commit-msg") == null)) return msg;
    const file = try std.fs.path.join(c.gpa, &.{ s.repo.path, "MERGE_MSG" });
    var lock = try @import("index.zig").Lock.acquire(c.io, try fmt(c.gpa, "{s}.lock", .{file}), file);
    defer lock.deinit(c.io);
    try lock.commit(c.io, msg);
    defer cwd().deleteFile(c.io, file) catch {};
    const p = try relative(s, file);
    if (try run(s, "prepare-commit-msg", &.{ p, "merge" }, .{ .no_edit = true }) != 0 or (verify and try run(s, "commit-msg", &.{p}, .{ .no_edit = true }) != 0)) return error.Refused;
    return cwd().readFileAlloc(c.io, file, c.gpa, .unlimited);
}
pub fn exists(s: *State, name: Str) !bool {
    return try locate(s, name) != null;
}

const Repo = @import("repo.zig").Repo;
const Config = @import("config.zig").Config;
pub fn state(c: *Ctx, r: *Repo, cfg: Config, receiving: bool) !State {
    const root = if (receiving or refs.boolean(cfg.get("core", "bare"), false)) r.path else c.env.get("GIT_WORK_TREE") orelse r.gitfile_root orelse std.fs.path.dirname(r.path) orelse ".";
    return .{ .ctx = c, .repo = r, .cfg = cfg, .root = root, .prefix = "" };
}
const hex = @import("transport.zig").hex;
pub fn push(c: *Ctx, r: *Repo, cfg: Config, name: Str, url: Str, changes: anytype) !bool {
    var s = try state(c, r, cfg, false);
    if (!try exists(&s, "pre-push")) return true;
    // Git walks advertised refs first, then appends new destinations in
    // refspec order. Keep the sender's update/report order untouched.
    const Change = @TypeOf(changes[0]);
    const ordered = try c.gpa.dupe(Change, changes);
    mem.sort(Change, ordered, {}, struct {
        fn lessThan(_: void, a: Change, b: Change) bool {
            if (mem.allEqual(u8, a.old.bytes(), 0)) return false;
            return mem.allEqual(u8, b.old.bytes(), 0) or mem.lessThan(u8, a.dst, b.dst);
        }
    }.lessThan);
    var input: std.Io.Writer.Allocating = .init(c.gpa);
    for (ordered) |change| try input.writer.print("{s} {s} {s} {s}\n", .{ change.hook_src, hex(c, change.new), change.dst, hex(c, change.old) });
    return try run(&s, "pre-push", &.{ name, url }, .{ .data = input.written() }) == 0;
}
pub fn receive(c: *Ctx, r: *const Repo, updates: []const refs.Update, before: bool) !void {
    var repo = r.*;
    var s = try state(c, &repo, try refs.readConfig(r), true);
    var data: std.Io.Writer.Allocating = .init(c.gpa);
    var names: std.ArrayList(Str) = .empty;
    for (updates) |u| {
        try data.writer.print("{s} {s} {s}\n", .{ hex(c, u.old.?), hex(c, u.new.?), u.name });
        try names.append(c.gpa, u.name);
    }
    if (before) {
        if (try run(&s, "pre-receive", &.{}, .{ .data = data.written() }) != 0) return error.PreReceive;
        if (try exists(&s, "update")) for (updates) |u| {
            if (try run(&s, "update", &.{ u.name, hex(c, u.old.?), hex(c, u.new.?) }, .{}) != 0) return error.UpdateHook;
        };
        const policy = s.cfg.get("receive", "denyCurrentBranch") orelse "";
        if (std.ascii.eqlIgnoreCase(policy, "updateInstead") and !refs.boolean(s.cfg.get("core", "bare"), false)) {
            var store = refs.Store{ .repo = r };
            const head = try store.follow("HEAD");
            for (updates) |u| if (eq(u.name, head.name)) {
                if (try run(&s, "push-to-checkout", &.{hex(c, u.new.?)}, .{ .required = true }) != 0) return error.UpdateHook;
            };
        }
    } else {
        _ = try run(&s, "post-receive", &.{}, .{ .data = data.written() });
        _ = try run(&s, "post-update", names.items, .{});
    }
}
pub const Transaction = struct {
    ctx: ?*Ctx = null,
    input: ?Str = null,
    pub fn prepare(t: *Transaction, tx: *refs.Transaction, updates: []const refs.Update) !void {
        const c = t.ctx orelse return;
        if (updates.len == 0) return;
        var repo = tx.store.repo.*;
        var s = try state(c, &repo, tx.cfg.*, false);
        if (!try exists(&s, "reference-transaction")) return;
        var data: std.Io.Writer.Allocating = .init(c.gpa);
        const zero = @import("object.zig").Oid{ .algo = repo.algo };
        for (updates) |u| {
            if (u.target != null) continue;
            const old = hex(c, u.old orelse zero);
            const new = hex(c, u.new orelse zero);
            try data.writer.print("{s} {s} {s}\n", .{ old, new, u.name });
            if (!u.no_deref) {
                const dest = try tx.store.follow(u.name);
                if (!eq(dest.name, u.name)) try data.writer.print("{s} {s} {s}\n", .{ old, new, dest.name });
            }
        }
        if (data.written().len == 0) return;
        t.input = data.written();
        if (try run(&s, "reference-transaction", &.{"prepared"}, .{ .data = t.input }) != 0) {
            tx.detail = "ref updates aborted by hook";
            return error.RefFailure;
        }
    }
    pub fn finish(t: Transaction, tx: *refs.Transaction) void {
        const data = t.input orelse return;
        var repo = tx.store.repo.*;
        var s = state(t.ctx.?, &repo, tx.cfg.*, false) catch return;
        _ = run(&s, "reference-transaction", &.{if (tx.committed) "committed" else "aborted"}, .{ .data = data }) catch {};
    }
};

pub fn checkout(s: *State, before: ?@import("object.zig").Oid, after: @import("object.zig").Oid, branch: bool) !void {
    const old = before orelse @import("object.zig").Oid{ .algo = s.repo.algo };
    if (try run(s, "post-checkout", &.{ hex(s.ctx, old), hex(s.ctx, after), if (branch) "1" else "0" }, .{}) != 0) s.code = 1;
}
