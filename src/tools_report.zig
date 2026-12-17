const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const repo = @import("repo.zig");
const Ctx = @import("main.zig").Ctx;
const zip = @import("export_zip.zig");
const time = @import("export_time.zig");
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const option = @import("cmd_patch.zig").option;
const fmt = @import("transport.zig").fmt;
const Str = []const u8;
const cwd = std.Io.Dir.cwd;
const Writer = std.Io.Writer;
const Lock = @import("index.zig").Lock;

fn suffix(c: *Ctx, pattern: Str) !Str {
    const now = time.now(c);
    const iso = try @import("log_date.zig").format(c, now, .iso);
    var b: Writer.Allocating = .init(c.gpa);
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] != '%' or i + 1 == pattern.len) {
            try b.writer.writeByte(pattern[i]);
            continue;
        }
        i += 1;
        try b.writer.writeAll(switch (pattern[i]) {
            '%' => "%",
            'Y' => iso[0..4],
            'y' => iso[2..4],
            'm' => iso[5..7],
            'd' => iso[8..10],
            'H' => iso[11..13],
            'M' => iso[14..16],
            'S' => iso[17..19],
            'F' => iso[0..10],
            'T' => iso[11..19],
            'z' => iso[20..],
            's' => now[0..mem.indexOfScalar(u8, now, ' ').?],
            else => pattern[i - 1 .. i + 1],
        });
    }
    return b.written();
}

const template =
    \\Thank you for filling out a Git bug report!
    \\Please answer the following questions to help us understand your issue.
    \\
    \\What did you do before the bug happened? (Steps to reproduce your issue)
    \\
    \\What did you expect to happen? (Expected behavior)
    \\
    \\What happened instead? (Actual behavior)
    \\
    \\What's different between what you expected and what actually happened?
    \\
    \\Anything else you want to add:
    \\
    \\Please review the rest of the bug report below.
    \\You can delete any lines you don't wish to share.
    \\
    \\
    \\[System Info]
    \\git version:
    \\
;
fn version(w: *Writer) !void {
    try w.print("git version 2.43.0\ncpu: {s}\nno commit associated with this build\nsizeof-long: {d}\nsizeof-size_t: {d}\nshell-path: /bin/sh\n", .{ @tagName(builtin.cpu.arch), @sizeOf(c_long), @sizeOf(usize) });
}
const hooks = [_]Str{ "applypatch-msg", "pre-applypatch", "post-applypatch", "pre-commit", "pre-merge-commit", "prepare-commit-msg", "commit-msg", "post-commit", "pre-rebase", "post-checkout", "post-merge", "pre-push", "pre-receive", "update", "proc-receive", "post-receive", "post-update", "reference-transaction", "push-to-checkout", "pre-auto-gc", "post-rewrite", "sendemail-validate", "fsmonitor-watchman", "p4-changelist", "p4-prepare-changelist", "p4-post-changelist", "p4-pre-submit", "post-index-change" };
fn report(c: *Ctx, r: ?*repo.Repo, path: Str) !void {
    const cfg = try @import("cmd_config.zig").read(c, r);
    var b: Writer.Allocating = .init(c.gpa);
    const w = &b.writer;
    try w.writeAll(template);
    try version(w);
    if (builtin.os.tag == .linux) {
        var uts: std.os.linux.utsname = undefined;
        if (std.os.linux.uname(&uts) == 0) try w.print("uname: {s} {s} {s} {s}\n", .{ mem.sliceTo(&uts.sysname, 0), mem.sliceTo(&uts.release, 0), mem.sliceTo(&uts.version, 0), mem.sliceTo(&uts.machine, 0) });
    } else try w.print("uname: {s}\n", .{@tagName(builtin.os.tag)});
    try w.print("compiler info: Zig {s}\nlibc info: {s}\n$SHELL (typically, interactive shell): {s}\n\n\n[Enabled Hooks]\n", .{ builtin.zig_version_string, if (builtin.link_libc) "linked" else "not linked", c.env.get("SHELL") orelse "<unset>" });
    if (r) |local| {
        const base = cfg.get("core", "hooksPath") orelse fmt(c, "{s}/hooks", .{if (local.common) |x| x.path else local.path});
        for (hooks) |hook| {
            const st = cwd().statFile(c.io, fmt(c, "{s}/{s}", .{ base, hook }), .{}) catch continue;
            if (st.kind == .file and repo.modeOf(st.permissions) & 0o111 != 0) try w.print("{s}\n", .{hook});
        }
    } else try w.writeAll("not run from a git repository - no hooks to show\n");
    const file = cwd().createFile(c.io, path, .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => c.die("unable to create '{s}': File exists", .{path}),
        else => return err,
    };
    {
        defer file.close(c.io);
        errdefer cwd().deleteFile(c.io, path) catch {};
        try file.writeStreamingAll(c.io, b.written());
    }
    try c.err.print("Created new report at '{s}'.\n", .{path});
    const editor = c.env.get("GIT_EDITOR") orelse cfg.get("core", "editor") orelse c.env.get("EDITOR") orelse return;
    if (eq(editor, ":")) return;
    try c.err.flush();
    var child = try std.process.spawn(c.io, .{ .argv = &.{ "sh", "-c", fmt(c, "{s} \"$1\"", .{editor}), "sh", try std.fs.path.resolve(c.gpa, &.{ try std.process.currentPathAlloc(c.io, c.gpa), path }) }, .environ_map = c.env });
    const term = try child.wait(c.io);
    if (term != .exited or term.exited != 0) return error.Refused;
}

fn available(c: *Ctx, w: *Writer, root: Str) !void {
    if (builtin.os.tag == .linux and @sizeOf(usize) == 8) {
        // Linux 64-bit statfs ABI. The kernel returns block counts, fsid,
        // name length, fragment size, flags, then four reserved words.
        const Stats = extern struct { kind: u64, size: u64, blocks: u64, free: u64, avail: u64, files: u64, ffree: u64, fsid: u64, namelen: u64, frsize: u64, flags: u64, spare: [4]u64 };
        var st: Stats = undefined;
        const path = try c.gpa.dupeZ(u8, root);
        if (std.os.linux.syscall2(.statfs, @intFromPtr(path.ptr), @intFromPtr(&st)) == 0) {
            const bytes = @as(f64, @floatFromInt(st.avail)) * @as(f64, @floatFromInt(st.size));
            return w.print("Available space on '{s}': {d:.2} GiB (mount flags 0x{x})\n", .{ root, bytes / 1073741824, st.flags });
        }
    }
    try w.writeAll("Available space: unknown\n");
}
fn stats(c: *Ctx, r: *repo.Repo, z: *zip.Zip) !void {
    const base = if (r.common) |x| x.path else r.path;
    var packs: Writer.Allocating = .init(c.gpa);
    var objects: Writer.Allocating = .init(c.gpa);
    try packs.writer.writeAll("Contents of .git/objects:\n");
    try objects.writer.print("Object directory stats for {s}/objects:\n", .{base});
    var dir = try r.commonDir().openDir(c.io, "objects", .{ .iterate = true });
    defer dir.close(c.io);
    var total: usize = 0;
    var it = dir.iterate();
    while (try it.next(c.io)) |entry| {
        if (entry.kind != .directory) continue;
        const pack = eq(entry.name, "pack");
        if (!pack and (entry.name.len != 2 or !std.ascii.isHex(entry.name[0]) or !std.ascii.isHex(entry.name[1]))) continue;
        var d = try dir.openDir(c.io, entry.name, .{ .iterate = true, .follow_symlinks = false });
        defer d.close(c.io);
        var files = d.iterate();
        var count: usize = 0;
        while (try files.next(c.io)) |f| {
            if (f.kind != .file) continue;
            if (pack) {
                const st = try d.statFile(c.io, f.name, .{});
                try packs.writer.print("{s:<70}{d:>18}\n", .{ f.name, st.size });
            } else if (f.name.len == r.algo.hexLen() - 2) count += 1;
        }
        if (!pack) {
            try objects.writer.print("{s} : {d:>7} files\n", .{ entry.name, count });
            total += count;
        }
    }
    try objects.writer.print("Total: {d} loose objects", .{total});
    try z.add("packs-local.txt", 0o100644, packs.written(), true);
    try z.add("objects-local.txt", 0o100644, objects.written(), true);
}

// Only descend below logs. Never follow symlinks into unrelated files.
fn collect(c: *Ctx, z: *zip.Zip, dir: std.Io.Dir, base: Str, recursive: bool) anyerror!void {
    var it = dir.iterate();
    while (try it.next(c.io)) |entry| {
        const path = fmt(c, "{s}/{s}", .{ base, entry.name });
        if (entry.kind == .directory and recursive) {
            var sub = try dir.openDir(c.io, entry.name, .{ .iterate = true, .follow_symlinks = false });
            defer sub.close(c.io);
            try collect(c, z, sub, path, true);
        }
        if (entry.kind != .file or mem.endsWith(u8, entry.name, ".lock")) continue;
        const data = try dir.readFileAlloc(c.io, entry.name, c.gpa, .unlimited);
        defer c.gpa.free(data);
        try z.add(path, 0o100644, data, mem.indexOfScalar(u8, data, 0) == null);
    }
}
fn diagnose(c: *Ctx, r: *repo.Repo, path: Str, all: bool) !void {
    const state = try @import("cmd_index.zig").initState(c, r, try std.process.currentPathAlloc(c.io, c.gpa));
    var log: Writer.Allocating = .init(c.gpa);
    try log.writer.writeAll("Collecting diagnostic info\n\n");
    try version(&log.writer);
    try log.writer.print("Repository root: {s}\n", .{state.root});
    try available(c, &log.writer, state.root);
    try c.out.writeAll(log.written());
    var lock = try Lock.acquire(c.io, fmt(c, "{s}.lock", .{path}), path);
    defer lock.deinit(c.io);
    var buf: [16384]u8 = undefined;
    var stream = lock.file.writerStreaming(c.io, &buf);
    const now = @import("log_date.zig").now(c);
    var z = zip.Zip{ .w = &stream.interface, .central = .init(c.gpa), .time = now, .dos = zip.dosTime(now, time.offset(c, now)), .level = 6 };
    try z.add("diagnostics.log", 0o100644, log.written(), true);
    try stats(c, r, &z);
    if (all) for ([_]Str{ ".", "hooks", "info", "logs", "objects/info" }) |name| {
        var dir = r.dir.openDir(c.io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
            if (err != error.FileNotFound) return err;
            try c.err.print("warning: could not archive missing directory '.git/{s}'\n", .{name});
            continue;
        };
        defer dir.close(c.io);
        try collect(c, &z, dir, if (eq(name, ".")) ".git" else fmt(c, ".git/{s}", .{name}), eq(name, "logs"));
    };
    try z.finish("");
    try stream.interface.flush();
    try lock.commit(c.io, "");
    try c.err.print("\nDiagnostics complete.\nAll of the gathered info is captured in '{s}'\n", .{path});
}

pub fn run(c: *Ctx, cmd: Str, args: []const [:0]const u8) !void {
    const bug = eq(cmd, "bugreport");
    var dir: Str = "";
    var pattern: Str = "%Y-%m-%d-%H%M";
    var mode: ?Str = if (bug) null else "stats";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (try option(args, &i, "-s") orelse try option(args, &i, "--suffix")) |v| pattern = v else if (try option(args, &i, "-o") orelse try option(args, &i, "--output-directory")) |v| dir = v else if (bug and eq(arg, "--diagnose")) mode = "stats" else if (bug and eq(arg, "--no-diagnose")) mode = null else if (bug and starts(arg, "--diagnose=")) mode = arg[11..] else if (!bug and starts(arg, "--mode=")) mode = arg[7..] else if (!bug and eq(arg, "--mode") and i + 1 < args.len) {
            i += 1;
            mode = args[i];
        } else {
            try c.err.print("error: unexpected argument '{s}'\n", .{arg});
            c.usage(fmt(c, "git {s} [-o <path>] [-s <format>]", .{cmd}));
        }
    }
    if (mode) |m| if (!eq(m, "all") and !eq(m, "stats")) {
        try c.err.print("error: invalid --{s} value '{s}'\n", .{ if (bug) "diagnose" else "mode", m });
        c.exit(129);
    };
    var failure: repo.OpenFailure = .{};
    var local: ?repo.Repo = repo.open(c.io, c.gpa, c.env, &failure) catch |err| if (bug and err == error.NotARepository) null else return err;
    defer if (local) |*r| r.deinit();
    const ext = try suffix(c, pattern);
    if (dir.len != 0) try cwd().createDirPath(c.io, dir);
    const prefix = if (dir.len == 0) "" else fmt(c, "{s}/", .{mem.trimEnd(u8, dir, "/")});
    if (mode) |m| try diagnose(c, if (local) |*r| r else return error.NotARepository, fmt(c, "{s}git-diagnostics-{s}.zip", .{ prefix, ext }), eq(m, "all"));
    if (bug) try report(c, if (local) |*r| r else null, fmt(c, "{s}git-bugreport-{s}.txt", .{ prefix, ext }));
}
