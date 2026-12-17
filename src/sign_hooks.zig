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
    var child = std.process.spawn(c.io, .{ .argv = argv, .environ_map = &env, .cwd = .{ .path = s.root }, .stdin = if (input) |f| .{ .file = f } else if (temp) |t| .{ .file = t.file } else .ignore, .stdout = .{ .file = std.Io.File.stderr() } }) catch {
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
