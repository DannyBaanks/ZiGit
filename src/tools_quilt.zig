//! Read quilt series directly. Reuse am's mail parser, patch planner and
//! rollback-capable publication, with one transaction per series entry.
const std = @import("std");
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const ci = @import("cmd_index.zig");
const mail = @import("patch_mail.zig");
const cmd = @import("cmd_patch.zig");
const refs = @import("refs.zig");
const commit = @import("commit.zig");
const tools = @import("tools.zig");
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const Str = []const u8;
const cwd = std.Io.Dir.cwd;

fn author(c: *Ctx, raw: Str) !commit.Ident {
    const id = @import("log.zig").identity(raw) catch return tools.fail(c, "malformed --author parameter", .{});
    if (id.name.len == 0 or id.email.len == 0 or id.date.len != 0 or mem.indexOfAny(u8, raw, "\n\r") != null) return tools.fail(c, "malformed --author parameter", .{});
    return id;
}

fn apply(s: *ci.State, name: Str, m: mail.Mail, who: commit.Ident, opts: @import("patch.zig").Options) !void {
    const c = s.ctx;
    var b = try @import("merge_store.zig").Batch.begin(s);
    defer b.deinit();
    const head = try refs.resolve(s.repo, "HEAD", null);
    const committer = (try @import("commit_ident.zig").resolve(c, &s.cfg, "COMMITTER", null, null)).ident;
    var id = who;
    id.date = if (m.date.len == 0) @import("export_time.zig").now(c) else try @import("patch_am.zig").authorDate(s, m.date);
    const base = std.fs.path.basename(name);
    const subject = if (m.subject.len != 0) m.subject else if (mem.endsWith(u8, base, ".patch")) base[0 .. base.len - 6] else base;
    const msg = try mem.concat(c.gpa, u8, &.{ subject, "\n\n", m.message });
    if (try cmd.stageMail(&b, m.diff, subject, false, true, opts, .{ .c = c }) != .clean) return error.Refused;
    const data = try commit.build(c.gpa, try ci.writeTree(s, &.{}), &.{head}, id, committer, msg);
    const next = try s.repo.writeObject(.commit, data);
    b.atomic_refs = true;
    try b.finish(try mem.concat(c.gpa, u8, &.{ "quiltimport: ", name }), &.{.{ .name = "HEAD", .old = head, .new = next }});
}

fn missing(c: *Ctx, path: Str, kind: Str) !void {
    try c.out.print("The \"{s}\" {s} does not exist.\n", .{ path, kind });
    return error.Refused;
}

pub fn run(c: *Ctx, args: []const [:0]const u8) !void {
    var r = c.openRepo();
    defer r.deinit();
    var s = try ci.initState(c, &r, try std.process.currentPathAlloc(c.io, c.gpa));
    s.cfg = try @import("cmd_config.zig").read(c, &r);
    var dir = c.env.get("QUILT_PATCHES") orelse @as(Str, "patches");
    var series = c.env.get("QUILT_SERIES");
    var fallback: ?commit.Ident = null;
    var dry = false;
    var info = mail.Options{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const v = args[i];
        if (eq(v, "-n") or eq(v, "--dry-run")) dry = true else if (eq(v, "--keep-non-patch")) info.keep = .other else if (try cmd.option(args, &i, "--patches")) |p| dir = p else if (try cmd.option(args, &i, "--series")) |p| series = p else if (try cmd.option(args, &i, "--author")) |p| fallback = try author(c, p) else c.usage("git quiltimport [--dry-run] [--author <author>] [--patches <dir>] [--series <file>] [--keep-non-patch]");
    }
    var patches = cwd().openDir(c.io, dir, .{}) catch return missing(c, dir, "directory");
    defer patches.close(c.io);
    const list = series orelse try std.fs.path.join(c.gpa, &.{ dir, "series" });
    const raw = cwd().readFileAlloc(c.io, list, c.gpa, .unlimited) catch return missing(c, list, "file");
    if (r.dir.access(c.io, "rebase-apply", .{})) |_| return tools.fail(c, "rebase-apply already exists", .{}) else |err| if (err != error.FileNotFound) return err;
    var buf: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(c.io, &buf);
    var lines = mem.tokenizeScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        var fields = mem.tokenizeAny(u8, line, " \t\r");
        const name = fields.next() orelse continue;
        if (starts(name, "#")) continue;
        var opts = @import("patch.zig").Options{};
        if (fields.next()) |level| {
            const rest = mem.trim(u8, fields.rest(), " \t\r");
            if (rest.len != 0 and !starts(rest, "#")) {
                try c.out.print("trailing garbage found in series file: {s}\n", .{rest});
                return error.Refused;
            }
            const n = if (starts(level, "-p")) std.fmt.parseInt(u16, level[2..], 10) catch null else null;
            if (n) |strip| {
                opts.strip = strip;
                opts.explicit = true;
            } else try c.out.writeAll("unable to parse patch level, ignoring it.\n");
        }
        const data = patches.readFileAlloc(c.io, name, c.gpa, .unlimited) catch |err| {
            if (err != error.FileNotFound) return err;
            try c.out.print("{s} doesn't exist. Skipping.\n", .{name});
            continue;
        };
        try c.out.print("{s}\n", .{name});
        const m = try mail.Mail.parse(c, data, info);
        var who = fallback;
        if (m.email.len != 0) who = .{ .name = m.name, .email = m.email, .date = "" };
        if (who == null) {
            try c.err.print("No author found in {s}\n", .{name});
            if (dry) continue;
            try c.out.print("---\n{s}", .{m.message});
            try c.out.flush();
            try c.err.flush();
            const text = try input.interface.takeDelimiter('\n') orelse return error.Refused;
            who = try author(c, text);
            try c.out.print("Author: {s} <{s}>\n", .{ who.?.name, who.?.email });
        }
        if (!dry) try apply(&s, name, m, who.?, opts);
    }
}
