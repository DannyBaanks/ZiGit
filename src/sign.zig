//! Detached signatures. Keep signer I/O separate from repository publication.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;
const Ctx = @import("main.zig").Ctx;
const Config = @import("config.zig").Config;
const Repo = @import("repo.zig").Repo;
const fmt = std.fmt.allocPrint;
const cwd = std.Io.Dir.cwd;

fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}
fn path(c: *Ctx, p: Str) !Str {
    if (mem.startsWith(u8, p, "~/")) return std.fs.path.join(c.gpa, &.{ c.env.get("HOME") orelse return error.NoHome, p[2..] });
    return p;
}
const Temp = struct {
    c: *Ctx,
    name: Str,
    file: std.Io.File,
    fn init(c: *Ctx, data: Str) !Temp {
        var nonce: [16]u8 = undefined;
        c.io.random(&nonce);
        const name = try fmt(c.gpa, "{s}/zigit-sign-{s}", .{ c.env.get("TMPDIR") orelse "/tmp", std.fmt.bytesToHex(nonce, .lower) });
        const file = try cwd().createFile(c.io, name, .{ .read = true, .exclusive = true, .permissions = if (std.Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file });
        const t = Temp{ .c = c, .name = name, .file = file };
        errdefer t.close();
        try file.writePositionalAll(c.io, data, 0);
        return t;
    }
    fn close(t: Temp) void {
        t.file.close(t.c.io);
        cwd().deleteFile(t.c.io, t.name) catch {};
    }
    fn read(t: Temp) !Str {
        const buf = try t.c.gpa.alloc(u8, @intCast((try t.file.stat(t.c.io)).size));
        return buf[0..try t.file.readPositionalAll(t.c.io, buf, 0)];
    }
};
const Output = struct { ok: bool, out: Str, err: Str };
fn run(c: *Ctx, argv: []const Str, data: Str) !Output {
    const input = try Temp.init(c, data);
    defer input.close();
    const out = try Temp.init(c, "");
    defer out.close();
    const err = try Temp.init(c, "");
    defer err.close();
    var child = try std.process.spawn(c.io, .{ .argv = argv, .environ_map = c.env, .stdin = .{ .file = input.file }, .stdout = .{ .file = out.file }, .stderr = .{ .file = err.file } });
    defer child.kill(c.io);
    const term = try child.wait(c.io);
    return .{ .ok = term == .exited and term.exited == 0, .out = try out.read(), .err = try err.read() };
}

const Format = enum {
    openpgp,
    ssh,
    x509,
    fn program(f: Format, cfg: *const Config) Str {
        return switch (f) {
            .openpgp => cfg.get("gpg.openpgp", "program") orelse cfg.get("gpg", "program") orelse "gpg",
            .ssh => cfg.get("gpg.ssh", "program") orelse "ssh-keygen",
            .x509 => cfg.get("gpg.x509", "program") orelse "gpgsm",
        };
    }
};
fn header(r: *const Repo) Str {
    return if (r.algo == .sha256) "gpgsig-sha256 " else "gpgsig ";
}
pub fn sign(c: *Ctx, r: *const Repo, cfg: *const Config, data: Str, who: @import("commit.zig").Ident, key: ?Str, tag: bool) !Str {
    const flag = key orelse if (@import("refs.zig").boolean(cfg.get(if (tag) "tag" else "commit", "gpgSign"), false)) @as(Str, "") else return data;
    const kind = std.meta.stringToEnum(Format, cfg.get("gpg", "format") orelse "openpgp") orelse return error.InvalidSignatureFormat;
    const program = kind.program(cfg);
    const id = if (flag.len != 0) flag else cfg.get("user", "signingkey") orelse if (kind == .ssh) {
        try c.err.writeAll("fatal: either user.signingkey or gpg.ssh.defaultKeyCommand needs to be configured\n");
        return error.Reported;
    } else try fmt(c.gpa, "{s} <{s}>", .{ who.name, who.email });
    var keyfile: ?Temp = null;
    defer if (keyfile) |t| t.close();
    const result = if (kind == .ssh) blk: {
        if (mem.startsWith(u8, id, "key::") or mem.startsWith(u8, id, "ssh-")) {
            keyfile = try Temp.init(c, if (mem.startsWith(u8, id, "key::")) id[5..] else id);
        }
        const file = if (keyfile) |t| t.name else try path(c, id);
        break :blk try run(c, &.{ program, "-Y", "sign", "-n", "git", "-f", file }, data);
    } else try run(c, &.{ program, "--status-fd=2", "-bsau", id }, data);
    if (!result.ok or result.out.len == 0 or (kind != .ssh and mem.indexOf(u8, result.err, "[GNUPG:] SIG_CREATED ") == null)) {
        try c.err.print("error: {s} failed to sign the data:\n{s}", .{ if (kind == .ssh) @as(Str, "ssh-keygen") else "gpg", if (result.err.len == 0) @as(Str, "(no gpg output)\n") else result.err });
        if (tag) {
            try c.err.writeAll("error: unable to sign the tag\nThe tag message has been left in .git/TAG_EDITMSG\n");
            return error.Reported;
        }
        try c.err.writeAll("fatal: failed to write commit object\n");
        return error.Reported;
    }
    const armor = try mem.replaceOwned(u8, c.gpa, result.out, "\r\n", "\n");
    if (tag) return mem.concat(c.gpa, u8, &.{ data, armor });
    const end = (mem.indexOf(u8, data, "\n\n") orelse return error.BadCommit) + 1;
    var out: std.Io.Writer.Allocating = .init(c.gpa);
    try out.writer.writeAll(data[0..end]);
    try out.writer.writeAll(header(r));
    var lines = mem.splitScalar(u8, mem.trimEnd(u8, armor, "\n"), '\n');
    while (lines.next()) |line| {
        try out.writer.writeAll(line);
        try out.writer.writeAll(if (lines.index == null) "\n" else "\n ");
    }
    try out.writer.writeAll(data[end..]);
    return out.written();
}
