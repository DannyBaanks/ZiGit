const std = @import("std");
const mem = std.mem;
const Session = @import("plumbing_refs.zig").Session;
const refs = @import("refs.zig");
const log = @import("log.zig");
const dates = @import("log_date.zig");
const obj = @import("object.zig");
const Oid = obj.Oid;
const Str = []const u8;
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const Writer = std.Io.Writer.Allocating;
const Ident = @import("commit.zig").Ident;
const extra = @import("plumbing_message.zig");
const people = [_]Str{ "author", "committer", "tagger", "creator" };

fn oneOf(text: Str, choices: []const Str) bool {
    for (choices) |v| if (eq(text, v)) return true;
    return false;
}

const Field = struct {
    key: Str,
    arg: Str,
    deref: bool,
    fn parse(atom: Str) Field {
        const deref = starts(atom, "*");
        const a = if (deref) atom[1..] else atom;
        const k = mem.sliceTo(a, ':');
        return .{ .key = k, .arg = if (k.len < a.len) a[k.len + 1 ..] else "", .deref = deref };
    }
};

fn bad(q: *Session, k: Str, arg: Str) noreturn {
    q.ctx.die("unrecognized %({s}) argument: {s}", .{ k, arg });
}

pub fn validate(q: *Session, atom: Str) !void {
    const field = Field.parse(atom);
    const k = field.key;
    const arg = field.arg;
    const ctx = q.ctx;
    if (oneOf(k, &.{ "refname", "symref", "upstream", "push" })) {
        if (arg.len == 0 or eq(arg, "short")) return;
        if (starts(arg, "lstrip=") or starts(arg, "rstrip=") or starts(arg, "strip=")) {
            _ = std.fmt.parseInt(i32, arg[mem.indexOfScalar(u8, arg, '=').? + 1 ..], 10) catch bad(q, k, arg);
            return;
        }
        if (eq(k, "upstream") or eq(k, "push")) {
            var parts = mem.splitScalar(u8, arg, ',');
            while (parts.next()) |v| if (!oneOf(v, &.{ "track", "trackshort", "nobracket", "remotename", "remoteref" })) bad(q, k, arg);
            return;
        }
        bad(q, k, arg);
    }
    if (oneOf(k, &.{ "objectname", "tree", "parent" })) {
        if (arg.len == 0 or eq(arg, "short")) return;
        if (!starts(arg, "short=")) bad(q, k, arg);
        if ((std.fmt.parseInt(usize, arg[6..], 10) catch 0) == 0) ctx.die("positive value expected '{s}' in %({s})", .{ arg[6..], atom });
        return;
    }
    if (eq(k, "ahead-behind")) {
        if (arg.len == 0) ctx.die("expected format: %(ahead-behind:<committish>)", .{});
        _ = @import("merge_base.zig").resolve(q.s.repo, arg) catch ctx.die("failed to find '{s}'", .{arg});
        return;
    }
    if (eq(k, "color")) {
        if (arg.len == 0) ctx.die("expected format: %(color:<color>)", .{});
        return;
    }
    if (eq(k, "describe")) {
        _ = try extra.describe(q, arg, null);
        return;
    }
    if (trailerArgs(k, arg)) |opts| {
        _ = try extra.trailers(q, opts, "");
        return;
    }
    if (eq(k, "contents")) {
        if (arg.len == 0 or oneOf(arg, &.{ "body", "subject", "signature", "size" })) return;
        if (starts(arg, "lines=")) {
            _ = std.fmt.parseInt(usize, arg[6..], 10) catch bad(q, k, arg);
            return;
        }
        bad(q, k, arg);
    }
    if (eq(k, "raw") or eq(k, "objectsize") or eq(k, "subject")) {
        if (eq(k, "raw") and arg.len == 0 and q.quote != .none and q.quote != .perl) ctx.die("--format=raw cannot be used with --python, --shell, --tcl", .{});
        if (arg.len != 0 and !eq(arg, if (eq(k, "raw")) "size" else if (eq(k, "subject")) "sanitize" else "disk")) bad(q, k, arg);
        return;
    }
    for (people) |person| if (starts(k, person)) {
        const part = k[person.len..];
        if (eq(part, "date")) return;
        if (eq(part, "email")) {
            var rest = arg;
            if (rest.len == 0) return;
            while (true) {
                if (starts(rest, "mailmap")) rest = rest[7..] else if (starts(rest, "trim")) rest = rest[4..] else if (starts(rest, "localpart")) rest = rest[9..] else bad(q, k, rest);
                if (rest.len == 0) return;
                if (rest[0] != ',') bad(q, k, rest);
                rest = rest[1..];
            }
        }
        if (eq(part, "name") and (arg.len == 0 or eq(arg, "mailmap"))) return;
        if (part.len == 0 and arg.len == 0) return;
    };
    if (!oneOf(k, &.{ "body", "objecttype", "object", "type", "tag", "numparent", "deltabase", "HEAD", "flag", "worktreepath" })) ctx.die("unknown field name: {s}", .{atom});
    if (arg.len != 0) ctx.die("%({s}) does not take arguments", .{k});
}

pub fn header(data: Str, key: Str) Str {
    var lines = mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) break;
        if (line.len > key.len and starts(line, key) and line[key.len] == ' ') return line[key.len + 1 ..];
    }
    return "";
}

fn date(q: *Session, raw: Str, arg: Str) !Str {
    if (raw.len == 0) return "";
    const local = eq(arg, "local") or mem.endsWith(u8, arg, "-local") or starts(arg, "format-local:");
    const text = if (local) q.s.fmt("{s} +0000", .{mem.sliceTo(raw, ' ')}) else raw;
    if (starts(arg, "format:") or starts(arg, "format-local:")) {
        const fmt = arg[mem.indexOfScalar(u8, arg, ':').? + 1 ..];
        const iso = dates.format(q.ctx, text, .iso) catch return "";
        const usual = try dates.format(q.ctx, text, .default);
        var out = Writer.init(q.ctx.gpa);
        var i: usize = 0;
        while (i < fmt.len) : (i += 1) {
            if (fmt[i] != '%' or i + 1 == fmt.len) {
                try out.writer.writeByte(fmt[i]);
                continue;
            }
            i += 1;
            const v: Str = switch (fmt[i]) {
                'Y' => iso[0..4],
                'y' => iso[2..4],
                'm' => iso[5..7],
                'd' => iso[8..10],
                'F' => iso[0..10],
                'H' => iso[11..13],
                'M' => iso[14..16],
                'S' => iso[17..19],
                'T' => iso[11..19],
                'R' => iso[11..16],
                'z' => iso[20..],
                's' => mem.sliceTo(text, ' '),
                'a' => usual[0..3],
                'b' => usual[4..7],
                '%' => "%",
                'n' => "\n",
                't' => "\t",
                else => fmt[i - 1 .. i + 1],
            };
            try out.writer.writeAll(v);
        }
        return out.written();
    }
    const key = if (mem.endsWith(u8, arg, "-local")) arg[0 .. arg.len - 6] else arg;
    const mode: dates.Mode =
        if (key.len == 0 or eq(key, "local")) .default else if (eq(key, "iso8601")) .iso else if (eq(key, "iso8601-strict")) .@"iso-strict" else if (eq(key, "rfc2822")) .rfc else std.meta.stringToEnum(dates.Mode, key) orelse q.ctx.die("unknown date format {s}", .{arg});
    const formatted = dates.format(q.ctx, text, mode) catch return "";
    return if (local and mode == .default) formatted[0 .. formatted.len - 6] else formatted;
}

fn mapped(q: *Session, ident: Ident) Ident {
    const r = q.s.repo;
    if (q.mailmap == null) {
        const root = r.gitfile_root orelse std.fs.path.dirname(r.path) orelse return ident;
        q.mailmap = std.Io.Dir.cwd().readFileAlloc(r.io, q.s.fmt("{s}/.mailmap", .{root}), r.gpa, .limited(1 << 20)) catch "";
    }
    var lines = mem.tokenizeScalar(u8, q.mailmap.?, '\n');
    var result = ident;
    while (lines.next()) |line| {
        if (starts(line, "#")) continue;
        const first = log.identity(line) catch continue;
        const old = log.identity(first.date) catch continue;
        if (!std.ascii.eqlIgnoreCase(old.email, ident.email) or (old.name.len > 0 and !eq(old.name, ident.name))) continue;
        if (first.name.len > 0) result.name = first.name;
        result.email = first.email;
    }
    return result;
}

fn shorten(q: *Session, name: Str, arg: Str) Str {
    if (eq(arg, "short")) {
        if (!refs.boolean(q.cfg.get("core", "warnambiguousrefs"), true) and starts(name, "refs/tags/")) return name[10..];
        return q.s.shorten(name);
    }
    const split = mem.indexOfScalar(u8, arg, '=') orelse return name;
    const n = std.fmt.parseInt(i32, arg[split + 1 ..], 10) catch return name;
    const count = mem.countScalar(u8, name, '/') + 1;
    const remove = if (n < 0) count -| @abs(n) else @as(usize, @intCast(n));
    if (remove >= count) return "";
    var result = name;
    for (0..remove) |_| result = if (starts(arg, "rstrip")) result[0..mem.lastIndexOfScalar(u8, result, '/').?] else result[mem.indexOfScalar(u8, result, '/').? + 1 ..];
    return result;
}

fn mappedRef(q: *Session, rule: Str, name: Str) ?Str {
    const spec = mem.trimStart(u8, rule, "+");
    const split = mem.indexOfScalar(u8, spec, ':') orelse return null;
    const src = spec[0..split];
    const dst = spec[split + 1 ..];
    if (eq(name, src)) return dst;
    if (mem.endsWith(u8, src, "*") and mem.endsWith(u8, dst, "*") and starts(name, src[0 .. src.len - 1])) return q.s.fmt("{s}{s}", .{ dst[0 .. dst.len - 1], name[src.len - 1 ..] });
    return null;
}

fn upstream(q: *Session, ref: refs.Ref, push: bool, arg: Str) !Str {
    if (!starts(ref.name, "refs/heads/")) return "";
    const branch = q.s.fmt("branch.{s}", .{ref.name[11..]});
    const origin = q.cfg.get(branch, "remote");
    const remote = if (push) q.cfg.get(branch, "pushRemote") orelse q.cfg.get("remote", "pushDefault") orelse origin orelse return "" else origin orelse return "";
    if (eq(arg, "remotename")) return remote;
    const section = q.s.fmt("remote.{s}", .{remote});
    var dest = q.cfg.get(branch, "merge");
    if (push) {
        if (q.cfg.get(section, "push")) |rule| dest = mappedRef(q, rule, ref.name) else if (eq(q.cfg.get("push", "default") orelse "", "current")) dest = ref.name;
    }
    const target = dest orelse return "";
    if (eq(arg, "remoteref")) return target;
    const tracking = if (eq(remote, ".")) target else mappedRef(q, q.cfg.get(section, "fetch") orelse return "", target) orelse return "";
    if (mem.indexOf(u8, arg, "track") == null) return shorten(q, tracking, arg);
    const short = eq(arg, "trackshort");
    const brackets = mem.indexOf(u8, arg, "nobracket") == null;
    const match = q.s.lookup(tracking) orelse return if (short) "" else if (brackets) "[gone]" else "gone";
    const counts = try q.counts(ref.value.oid.?, match.oid);
    const a = counts[0];
    const b = counts[1];
    if (short) return if (a == 0) (if (b == 0) "=" else "<") else if (b == 0) ">" else "<>";
    if (a == 0 and b == 0) return "";
    const label = if (a == 0) q.s.fmt("behind {d}", .{b}) else if (b == 0) q.s.fmt("ahead {d}", .{a}) else q.s.fmt("ahead {d}, behind {d}", .{ a, b });
    return if (brackets) q.s.fmt("[{s}]", .{label}) else label;
}

fn worktree(q: *Session, name: Str) !Str {
    const r = q.s.repo;
    const d = r.commonDir();
    const main = d.readFileAlloc(r.io, "HEAD", r.gpa, .limited(4096)) catch "";
    if (eq(mem.trimEnd(u8, main, "\n"), q.s.fmt("ref: {s}", .{name}))) {
        const dir = if (r.common) |c| c.path else r.path;
        return std.fs.path.dirname(dir) orelse "";
    }
    var linked = d.openDir(r.io, "worktrees", .{ .iterate = true }) catch return "";
    defer linked.close(r.io);
    var it = linked.iterate();
    while (try it.next(r.io)) |entry| {
        const head = linked.readFileAlloc(r.io, q.s.fmt("{s}/HEAD", .{entry.name}), r.gpa, .limited(4096)) catch continue;
        if (!eq(mem.trimEnd(u8, head, "\n"), q.s.fmt("ref: {s}", .{name}))) continue;
        const path = try linked.readFileAlloc(r.io, q.s.fmt("{s}/gitdir", .{entry.name}), r.gpa, .limited(4096));
        return std.fs.path.dirname(path) orelse "";
    }
    return "";
}

fn trailerArgs(k: Str, arg: Str) ?Str {
    if (eq(k, "trailers")) return arg;
    if (eq(k, "contents")) {
        if (eq(arg, "trailers")) return "";
        if (starts(arg, "trailers:")) return arg[9..];
    }
    return null;
}

fn message(q: *Session, raw: Str, k: Str, arg: Str) !Str {
    if (eq(k, "contents") and arg.len == 0) return raw;
    if (eq(arg, "size")) return q.s.fmt("{d}", .{raw.len});
    var sig = raw.len;
    for ([_]Str{ "-----BEGIN PGP SIGNATURE-----", "-----BEGIN SSH SIGNATURE-----", "-----BEGIN SIGNED MESSAGE-----" }) |prefix| {
        if (mem.indexOf(u8, raw, prefix)) |i| if (i == 0 or raw[i - 1] == '\n') {
            sig = @min(sig, i);
        };
    }
    const text = raw[0..sig];
    if (trailerArgs(k, arg)) |opts| return extra.trailers(q, opts, text);
    if (eq(arg, "signature")) return raw[sig..];
    if (starts(arg, "lines=")) {
        const n = try std.fmt.parseInt(usize, arg[6..], 10);
        var out = Writer.init(q.ctx.gpa);
        var lines = mem.splitScalar(u8, text, '\n');
        for (0..n) |i| {
            const line = lines.next() orelse break;
            if (line.len == 0 and lines.index == null) break;
            if (i != 0) try out.writer.writeAll("\n    ");
            try out.writer.writeAll(line);
        }
        return out.written();
    }
    const msg = try log.Message.parse(q.ctx.gpa, text);
    if (eq(k, "body")) return q.s.fmt("{s}{s}", .{ msg.body, raw[sig..] });
    if (eq(arg, "body")) return msg.body;
    if (!eq(arg, "sanitize")) return msg.subject;
    var out = Writer.init(q.ctx.gpa);
    var dash = false;
    for (msg.subject) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.') {
            if (dash and out.writer.end != 0) try out.writer.writeByte('-');
            dash = false;
            if (c != '.' or !mem.endsWith(u8, out.written(), ".")) try out.writer.writeByte(c);
        } else dash = true;
    }
    return mem.trimEnd(u8, out.written(), ".");
}

const Loaded = struct { id: Oid, obj: obj.Object, storage: ?@import("plumbing.zig").Storage };

pub const Item = struct {
    ref: refs.Ref,
    q: *Session,
    raw: ?Loaded = null,
    target: ?Loaded = null,

    fn load(item: *Item, id: Oid) Loaded {
        const r = item.q.s.repo;
        var buf: [64]u8 = undefined;
        const value = r.readObject(&id) catch item.q.ctx.die("missing object {s} for {s}", .{ id.hex(&buf), item.ref.name });
        return .{ .id = id, .obj = value, .storage = @import("plumbing.zig").storage(r, id) catch null };
    }

    fn oidText(item: *Item, id: Oid, arg: Str) !Str {
        const n = if (eq(arg, "short")) std.fmt.parseInt(usize, item.q.cfg.get("core", "abbrev") orelse "7", 10) catch 7 else if (starts(arg, "short=")) try std.fmt.parseInt(usize, arg[6..], 10) else 64;
        var buf: [64]u8 = undefined;
        return item.q.ctx.gpa.dupe(u8, refs.abbrev(item.q.s.repo, id, n, &buf));
    }

    pub fn get(item: *Item, atom: Str, sorting: bool) !Str {
        const q = item.q;
        const s = &q.s;
        const r = s.repo;
        const field = Field.parse(atom);
        const k = field.key;
        const arg = field.arg;
        const ref = item.ref;
        const id = ref.value.oid.?;
        if (eq(k, "refname") or eq(k, "symref")) {
            const name = if (eq(k, "refname")) ref.name else ref.value.target orelse return "";
            const value = shorten(q, name, arg);
            return if (field.deref) s.fmt("{s}^{{}}", .{value}) else value;
        }
        if (eq(k, "HEAD")) return if (eq(ref.name, q.head)) "*" else " ";
        if (eq(k, "worktreepath")) return worktree(q, ref.name);
        if (eq(k, "flag")) {
            const in_pack = (try s.pack()).contains(ref.name);
            return if (ref.value.target != null) "symref" else if (in_pack) "packed" else "";
        }
        if (eq(k, "upstream") or eq(k, "push")) return upstream(q, ref, eq(k, "push"), arg);
        if (eq(k, "color")) {
            if (!q.color) return "";
            for ([_]Str{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" }, 30..) |color, n| if (eq(color, arg)) return s.fmt("\x1b[{d}m", .{n});
            return "\x1b[m";
        }
        if (eq(k, "ahead-behind")) {
            const base = try @import("merge_base.zig").resolve(r, arg);
            const counts = try q.counts(refs.peel(r, id, .commit) catch return "", base);
            return s.fmt("{d} {d}", .{ counts[0], counts[1] });
        }
        if (eq(k, "objectname") and !field.deref) return item.oidText(id, arg);
        if (item.raw == null) item.raw = item.load(id);
        var data = item.raw.?;
        if (field.deref) {
            if (data.obj.kind != .tag) return "";
            if (item.target == null) item.target = item.load(try Oid.parseHex(r.algo, header(data.obj.data, "object")));
            if (!eq(@tagName(item.target.?.obj.kind), header(data.obj.data, "type"))) q.ctx.die("bad tag {s}", .{ref.name});
            data = item.target.?;
        }
        const kind = data.obj.kind;
        const bytes = data.obj.data;
        if (eq(k, "describe")) return extra.describe(q, arg, data.id);
        if (eq(k, "objectname")) return item.oidText(data.id, arg);
        if (eq(k, "objecttype")) return @tagName(kind);
        if (eq(k, "raw")) return if (arg.len == 0) bytes else s.fmt("{d}", .{bytes.len});
        if (eq(k, "objectsize")) return s.fmt("{d}", .{if (arg.len == 0) bytes.len else (data.storage orelse return error.NoStorage).disk});
        if (eq(k, "deltabase")) return item.oidText((data.storage orelse return error.NoStorage).base, "");
        if (kind != .commit and kind != .tag) return "";
        if (oneOf(k, &.{ "tag", "type", "object" })) return if (kind == .tag) header(bytes, k) else "";
        if (eq(k, "tree")) return if (kind == .commit) item.oidText(try Oid.parseHex(r.algo, header(bytes, k)), arg) else "";
        if (eq(k, "parent") or eq(k, "numparent")) {
            if (kind != .commit) return "";
            var lines = mem.splitScalar(u8, bytes, '\n');
            var count: usize = 0;
            var out = Writer.init(r.gpa);
            while (lines.next()) |line| {
                if (line.len == 0) break;
                if (!starts(line, "parent ")) continue;
                if (count != 0) try out.writer.writeByte(' ');
                try out.writer.writeAll(try item.oidText(try Oid.parseHex(r.algo, line[7..]), arg));
                count += 1;
            }
            return if (eq(k, "numparent")) s.fmt("{d}", .{count}) else out.written();
        }
        for (people) |person| if (starts(k, person)) {
            const part = k[person.len..];
            const role = if (eq(person, "creator")) (if (kind == .tag) @as(Str, "tagger") else "committer") else person;
            const line = header(bytes, role);
            if (part.len == 0) return line;
            var ident = log.identity(line) catch return "";
            if (mem.indexOf(u8, arg, "mailmap") != null) ident = mapped(q, ident);
            if (eq(part, "name")) return ident.name;
            if (eq(part, "date")) return date(q, ident.date, if (sorting and arg.len == 0) "unix" else arg);
            if (mem.indexOf(u8, arg, "localpart") != null) return mem.sliceTo(ident.email, '@');
            if (mem.indexOf(u8, arg, "trim") != null) return ident.email;
            return s.fmt("<{s}>", .{ident.email});
        };
        return message(q, @import("history_tag.zig").body(bytes), k, arg);
    }
};
