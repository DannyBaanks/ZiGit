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
pub const Temp = struct {
    c: *Ctx,
    name: Str,
    file: std.Io.File,
    pub fn init(c: *Ctx, data: Str) !Temp {
        var nonce: [16]u8 = undefined;
        c.io.random(&nonce);
        const name = try fmt(c.gpa, "{s}/zigit-sign-{s}", .{ c.env.get("TMPDIR") orelse "/tmp", std.fmt.bytesToHex(nonce, .lower) });
        const file = try cwd().createFile(c.io, name, .{ .read = true, .exclusive = true, .permissions = if (std.Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file });
        const t = Temp{ .c = c, .name = name, .file = file };
        errdefer t.close();
        try file.writePositionalAll(c.io, data, 0);
        return t;
    }
    pub fn close(t: Temp) void {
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
    const format = cfg.get("gpg", "format") orelse "openpgp";
    const kind = std.meta.stringToEnum(Format, format) orelse {
        try c.err.print("error: invalid value for 'gpg.format': '{s}'\n", .{format});
        for (cfg.entries.items) |entry| {
            if (entry.line == 0 and std.ascii.eqlIgnoreCase(entry.name, "gpg.format") and eq(entry.value, format))
                c.die("unable to parse 'gpg.format' from command-line config", .{});
        }
        c.die("unable to parse 'gpg.format'", .{});
    };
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

pub const Result = struct {
    status: Str = "N",
    signer: Str = "",
    key: Str = "",
    fingerprint: Str = "",
    primary: Str = "",
    trust: Str = "undefined",
    text: Str = "",
    raw: Str = "",
    payload: Str = "",
    valid: bool = false,
    pub fn field(self: Result, code: u8) Str {
        return switch (code) {
            '?' => self.status,
            'S' => self.signer,
            'K' => self.key,
            'F' => self.fingerprint,
            'P' => self.primary,
            'T' => self.trust,
            'G' => self.text,
            else => unreachable,
        };
    }
};
fn trustLevel(value: Str) !usize {
    for ([_]Str{ "undefined", "never", "marginal", "fully", "ultimate" }, 0..) |name, i| if (std.ascii.eqlIgnoreCase(value, name)) return i;
    return error.InvalidTrustLevel;
}
fn gpg(c: *Ctx, kind: Format, program: Str, file: Str, data: Str) !Result {
    const output = try run(c, if (kind == .openpgp) &.{ program, "--status-fd=1", "--keyid-format=long", "--verify", file, "-" } else &.{ program, "--status-fd=1", "--verify", file, "-" }, data);
    var result = Result{ .text = output.err, .raw = output.out };
    var lines = mem.tokenizeScalar(u8, output.out, '\n');
    var good = false;
    var saw_valid = false;
    while (lines.next()) |line| {
        if (!mem.startsWith(u8, line, "[GNUPG:] ")) continue;
        var words = mem.tokenizeScalar(u8, line[9..], ' ');
        const code = words.next() orelse continue;
        if (eq(code, "NEWSIG")) {
            // A later signature must not supply a missing VALIDSIG.
            if (!eq(result.status, "N")) return failedStatus(result);
        } else if (eq(code, "VALIDSIG")) {
            if (kind == .openpgp and saw_valid) return failedStatus(result);
            result.fingerprint = words.next() orelse "";
            saw_valid = true;
            if (kind == .openpgp and eq(result.status, "G") and result.fingerprint.len == 0) return failedStatus(result);
            for (0..8) |_| _ = words.next();
            result.primary = words.next() orelse "";
        } else if (mem.startsWith(u8, code, "TRUST_")) {
            _ = trustLevel(code[6..]) catch return failedStatus(result);
            result.trust = try std.ascii.allocLowerString(c.gpa, code[6..]);
        } else {
            const status: Str = if (eq(code, "GOODSIG")) "G" else if (eq(code, "BADSIG")) "B" else if (eq(code, "ERRSIG")) "E" else if (eq(code, "EXPSIG")) "X" else if (eq(code, "EXPKEYSIG")) "Y" else if (eq(code, "REVKEYSIG")) "R" else continue;
            if (!eq(result.status, "N") or (kind == .openpgp and saw_valid)) return failedStatus(result);
            result.status = status;
            result.key = words.next() orelse "";
            // Git looks for a newline-delimited GOODSIG after the preamble.
            good = eq(status, "G") and line.ptr != output.out.ptr and result.key.len != 0;
            if (!eq(status, "E")) result.signer = words.rest();
        }
    }
    if (eq(result.status, "G")) {
        if (kind == .openpgp and (!saw_valid or result.key.len == 0)) return failedStatus(result);
        if (eq(result.trust, "undefined") or eq(result.trust, "never")) result.status = "U";
        result.valid = output.ok and good;
    }
    return result;
}
fn failedStatus(result: Result) Result {
    return .{ .status = "E", .text = result.text, .raw = result.raw, .trust = result.trust };
}
fn ssh(c: *Ctx, cfg: *const Config, program: Str, file: Str, data: Str, date: ?Str) !Result {
    const allowed = try path(c, cfg.get("gpg.ssh", "allowedSignersFile") orelse {
        try c.err.writeAll("error: gpg.ssh.allowedSignersFile needs to be configured and exist for ssh signature verification\n");
        return .{};
    });
    var options: std.ArrayList(Str) = .empty;
    if (date) |raw| {
        const stamp = try fmt(c.gpa, "{s} +0000", .{mem.sliceTo(raw, ' ')});
        const time = try @import("log_date.zig").format(c, stamp, .iso);
        try options.appendSlice(c.gpa, &.{ "-O", try fmt(c.gpa, "verify-time={s}{s}{s}{s}{s}{s}Z", .{ time[0..4], time[5..7], time[8..10], time[11..13], time[14..16], time[17..19] }) });
    }
    const find = try run(c, try mem.concat(c.gpa, Str, &.{ &.{ program, "-Y", "find-principals", "-f", allowed, "-s", file }, options.items }), "");
    if (cfg.get("gpg.ssh", "revocationFile")) |revoked| try options.appendSlice(c.gpa, &.{ "-r", try path(c, revoked) });
    var principals = mem.tokenizeScalar(u8, find.out, '\n');
    var principal: Str = "";
    var result: Output = undefined;
    if (find.ok and find.out.len != 0) {
        while (principals.next()) |id| {
            principal = id;
            result = try run(c, try mem.concat(c.gpa, Str, &.{ &.{ program, "-Y", "verify", "-n", "git", "-f", allowed, "-I", id, "-s", file }, options.items }), data);
            if (result.ok) break;
        } else if (principal.len == 0) return .{ .status = "E" };
    } else result = try run(c, &.{ program, "-Y", "check-novalidate", "-n", "git", "-s", file }, data);
    const text = try mem.concat(c.gpa, u8, &.{ result.out, result.err, if (find.ok) "" else find.err });
    const key = if (mem.indexOf(u8, result.out, " key ")) |i| mem.sliceTo(result.out[i + 5 ..], '\n') else "";
    const valid = result.ok and principal.len != 0 and mem.startsWith(u8, result.out, "Good \"git\" signature for ");
    return .{ .status = if (valid) "G" else if (result.ok) "U" else "B", .signer = if (valid) principal else "", .key = key, .fingerprint = key, .trust = if (valid) "fully" else "undefined", .text = text, .raw = text, .valid = valid };
}
fn detect(sig: Str) ?Format {
    if (mem.startsWith(u8, sig, "-----BEGIN SSH SIGNATURE-----")) return .ssh;
    if (mem.startsWith(u8, sig, "-----BEGIN SIGNED MESSAGE-----")) return .x509;
    if (mem.startsWith(u8, sig, "-----BEGIN PGP SIGNATURE-----") or mem.startsWith(u8, sig, "-----BEGIN PGP MESSAGE-----")) return .openpgp;
    return null;
}
pub fn verify(c: *Ctx, r: *const Repo, cfg: *const Config, oid: @import("object.zig").Oid) !Result {
    const obj = try r.readObject(&oid);
    const data = obj.data;
    var payload: Str = undefined;
    var sig: Str = "";
    var date: ?Str = null;
    if (obj.kind == .tag) {
        const start = (mem.indexOf(u8, data, "\n\n") orelse return .{}) + 2;
        var i = start;
        while (i < data.len) {
            if (detect(data[i..]) != null) break;
            i = (mem.indexOfScalarPos(u8, data, i, '\n') orelse return .{}) + 1;
        }
        sig = data[i..];
        payload = data[0..i];
        if (@import("history_tag.zig").tagger(data)) |who| date = who.date;
    } else {
        const end = (mem.indexOf(u8, data, "\n\n") orelse return .{}) + 1;
        var bytes: std.Io.Writer.Allocating = .init(c.gpa);
        var armor: std.Io.Writer.Allocating = .init(c.gpa);
        var i: usize = 0;
        while (i < end) {
            const j = mem.indexOfScalarPos(u8, data, i, '\n') orelse return .{};
            const line = data[i..j];
            i = j + 1;
            if (mem.startsWith(u8, line, "committer ")) date = (@import("log.zig").identity(line[10..]) catch return .{}).date;
            if (mem.startsWith(u8, line, "gpgsig ") or mem.startsWith(u8, line, "gpgsig-sha256 ")) {
                const selected = mem.startsWith(u8, line, header(r));
                if (selected) {
                    if (armor.written().len != 0) return .{ .status = "E" };
                    try armor.writer.print("{s}\n", .{line[header(r).len..]});
                }
                while (i < end and data[i] == ' ') {
                    const next = (mem.indexOfScalarPos(u8, data, i, '\n') orelse return .{}) + 1;
                    if (selected) try armor.writer.writeAll(data[i + 1 .. next]);
                    i = next;
                }
            } else try bytes.writer.print("{s}\n", .{line});
        }
        try bytes.writer.writeAll(data[end..]);
        payload = bytes.written();
        sig = armor.written();
    }
    const kind = detect(sig) orelse return .{};
    const file = try Temp.init(c, sig);
    defer file.close();
    const program = kind.program(cfg);
    var result = if (kind == .ssh) try ssh(c, cfg, program, file.name, payload, date) else try gpg(c, kind, program, file.name, payload);
    result.payload = payload;
    if (try trustLevel(result.trust) < try trustLevel(cfg.get("gpg", "minTrustLevel") orelse "undefined")) result.valid = false;
    return result;
}
