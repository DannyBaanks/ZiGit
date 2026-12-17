//! mbox framing is independent from MIME decoding. Retain patch bytes,
//! including the mail signature, for am's saved patch and mailinfo output.
const std = @import("std");
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const State = @import("cmd_index.zig").State;
const Str = []const u8;
const Args = []const [:0]const u8;
const patch = @import("patch.zig");
const starts = patch.starts;
const eq = patch.eq;
const equal = std.ascii.eqlIgnoreCase;
const cwd = std.Io.Dir.cwd;
const Alloc = mem.Allocator;
const List = std.ArrayList(Str);
const option = @import("cmd_patch.zig").option;
fn envelope(line: Str) bool {
    if (!starts(line, "From ") or line.len < 20) return false;
    const time = mem.lastIndexOfScalar(u8, line, ':') orelse return false;
    return time >= 3 and line[time - 3] == ':' and time + 2 < line.len and std.ascii.isDigit(line[time + 2]);
}
pub const Split = struct {
    bare: bool = false,
    keep_cr: bool = false,
    rd: bool = false,
    pub fn messages(o: Split, c: *Ctx, raw: Str) ![]const Str {
        var input = mem.trimStart(u8, raw, " \t\n\r");
        if (!o.keep_cr) input = try mem.replaceOwned(u8, c.gpa, input, "\r\n", "\n");
        if (input.len == 0) return &.{};
        var result: List = .empty;
        var buf: std.Io.Writer.Allocating = .init(c.gpa);
        const lines = try patch.split(c.gpa, input);
        const single = !envelope(lines[0]);
        if (single and !o.bare) return error.BadMailbox;
        for (lines, 0..) |line, i| {
            if (!single and i != 0 and envelope(line)) {
                try result.append(c.gpa, buf.written());
                buf = .init(c.gpa);
            }
            const undo = o.rd and line[0] == '>' and starts(mem.trimStart(u8, line, ">"), "From ");
            try buf.writer.writeAll(line[@intFromBool(undo)..]);
        }
        try result.append(c.gpa, buf.written());
        return result.items;
    }
};
pub fn readInput(c: *Ctx, path: Str) !Str {
    if (eq(path, "-")) return c.readStdin();
    return cwd().readFileAlloc(c.io, path, c.gpa, .unlimited);
}
pub fn mailsplit(c: *Ctx, args: Args) !u8 {
    var o: Split = .{};
    var dir: ?Str = null;
    var start: usize = 0;
    var width: usize = 4;
    var paths: List = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-b")) {
            o.bare = true;
        } else if (eq(arg, "--mboxrd")) {
            o.rd = true;
        } else if (eq(arg, "--keep-cr")) {
            o.keep_cr = true;
        } else if (eq(arg, "--")) {
            for (args[i + 1 ..]) |name| try paths.append(c.gpa, name);
            break;
        } else if (try option(args, &i, "-o")) |name| {
            dir = name;
        } else if (try option(args, &i, "-d")) |n| {
            width = try std.fmt.parseInt(u8, n, 10);
            if (width > 9 or width == 0) return error.Usage;
        } else if (try option(args, &i, "-f")) |n| {
            start = try std.fmt.parseInt(u32, n, 10);
        } else if (starts(arg, "-") and arg.len > 1) return error.Usage else try paths.append(c.gpa, arg);
    }
    const dest = dir orelse paths.pop() orelse return error.Usage;
    if (paths.items.len == 0) try paths.append(c.gpa, "-");
    var total: usize = 0;
    for (paths.items) |path| {
        const data = try readInput(c, path);
        const mails = o.messages(c, data) catch |e| {
            if (e != error.BadMailbox) return e;
            try c.err.writeAll("corrupt mailbox\n");
            return 1;
        };
        for (mails) |mail| {
            total += 1;
            const name = try std.fmt.allocPrint(c.gpa, "{s}/{d:0>[2]}", .{ dest, start + total, width });
            const file = cwd().createFile(c.io, name, .{ .exclusive = true }) catch |e| {
                if (e == error.PathAlreadyExists) c.die("unable to create '{s}': File exists", .{name});
                return e;
            };
            defer file.close(c.io);
            errdefer cwd().deleteFile(c.io, name) catch {};
            try file.writeStreamingAll(c.io, mail);
        }
    }
    try c.out.print("{d}\n", .{total});
    return 0;
}
fn qp(a: Alloc, raw: Str, header: bool) !Str {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '=') {
            if (starts(raw[i..], "=\n")) {
                i += 1;
                continue;
            }
            if (starts(raw[i..], "=\r\n")) {
                i += 2;
                continue;
            }
            if (i + 2 < raw.len) if (std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16)) |v| {
                try out.append(a, v);
                i += 2;
                continue;
            } else |_| {};
        }
        try out.append(a, if (header and raw[i] == '_') ' ' else raw[i]);
    }
    return out.items;
}
fn base64(a: Alloc, raw: Str) !Str {
    var chars: std.ArrayList(u8) = .empty;
    var parts = mem.tokenizeAny(u8, raw, " \t\r\n");
    while (parts.next()) |text| try chars.appendSlice(a, text);
    const decoder = std.base64.standard.Decoder;
    const dest = try a.alloc(u8, decoder.calcSizeForSlice(chars.items) catch return raw);
    decoder.decode(dest, chars.items) catch return raw;
    return dest;
}
fn charset(a: Alloc, raw: Str, encoding: Str) !Str {
    if (!(equal(encoding, "iso8859-1") or equal(encoding, "iso-8859-1") or equal(encoding, "latin1") or equal(encoding, "latin-1"))) return raw;
    var out: std.ArrayList(u8) = .empty;
    for (raw) |ch| {
        if (ch < 128) try out.append(a, ch) else try out.appendSlice(a, &.{ 0xc0 | (ch >> 6), 0x80 | (ch & 63) });
    }
    return out.items;
}
fn words(a: Alloc, raw: Str, utf: bool) !Str {
    var rest = raw;
    var out: std.Io.Writer.Allocating = .init(a);
    var prev = false;
    while (mem.indexOf(u8, rest, "=?")) |at| {
        const enc = mem.indexOfScalarPos(u8, rest, at + 2, '?') orelse break;
        if (enc + 3 > rest.len or rest[enc + 2] != '?') break;
        const end = mem.indexOfPos(u8, rest, enc + 3, "?=") orelse break;
        const word = rest[enc + 3 .. end];
        const decoded = switch (std.ascii.toLower(rest[enc + 1])) {
            'q' => try qp(a, word, true),
            'b' => try base64(a, word),
            else => break,
        };
        if (!prev or mem.trim(u8, rest[0..at], " \t").len != 0) try out.writer.writeAll(rest[0..at]);
        try out.writer.writeAll(if (utf) try charset(a, decoded, rest[at + 2 .. enc]) else decoded);
        rest = rest[end + 2 ..];
        prev = true;
    }
    try out.writer.writeAll(rest);
    return out.written();
}
fn squeeze(a: Alloc, text: Str) !Str {
    var parts = mem.tokenizeAny(u8, text, " \t\n\r");
    var out: List = .empty;
    while (parts.next()) |v| try out.append(a, v);
    return mem.join(a, " ", out.items);
}
pub const Options = struct {
    keep: enum { none, all, other } = .none,
    utf: bool = true,
    scissors: bool = false,
    inbody: bool = true,
    message_id: bool = false,
    quoted: enum { warn, nowarn, strip } = .warn,
    fn subject(o: Options, a: Alloc, text: Str) !Str {
        var rest = mem.trim(u8, text, " \t\r\n");
        if (o.keep == .all) return rest;
        var tokens: List = .empty;
        while (rest.len != 0) {
            if (rest.len >= 3 and equal(rest[0..3], "Re:")) {
                rest = rest[3..];
            } else if (rest[0] == ':') {
                rest = rest[1..];
            } else if (rest[0] == '[') {
                const end = mem.indexOfScalar(u8, rest, ']') orelse break;
                if (o.keep == .other and mem.indexOf(u8, rest[0..end], "PATCH") == null) try tokens.append(a, rest[0 .. end + 1]);
                rest = rest[end + 1 ..];
            } else break;
            rest = mem.trimStart(u8, rest, " \t");
        }
        try tokens.append(a, rest);
        return squeeze(a, try mem.join(a, " ", tokens.items));
    }
};
const Headers = struct {
    body_date: bool = false,
    from: ?Str = null,
    date: ?Str = null,
    subject: ?Str = null,
    id: ?Str = null,
    encoding: Str = "",
    content: Str = "",
    fn read(h: *Headers, a: Alloc, lines: []const Str, i: *usize, inbody: bool) !void {
        while (i.* < lines.len) {
            const l = mem.trimEnd(u8, lines[i.*], "\r\n");
            if (l.len == 0) {
                i.* += 1;
                break;
            }
            if (envelope(l) or (starts(l, ">From ") and envelope(l[1..]))) {
                i.* += 1;
                continue;
            }
            const colon = mem.indexOfScalar(u8, l, ':') orelse break;
            const key = l[0..colon];
            if (mem.indexOfAny(u8, key, " \t") != null) break;
            const field: ?*?Str = if (equal(key, "from")) &h.from else if (equal(key, "date")) &h.date else if (equal(key, "subject")) &h.subject else if (equal(key, "message-id")) &h.id else null;
            if (inbody and field == null) break;
            var value = mem.trim(u8, l[colon + 1 ..], " \t");
            i.* += 1;
            while (i.* < lines.len and (lines[i.*][0] == ' ' or lines[i.*][0] == '\t')) : (i.* += 1)
                value = try mem.concat(a, u8, &.{ value, " ", mem.trim(u8, lines[i.*], " \t\r\n") });
            if (field) |ptr| {
                if (inbody and equal(key, "Date")) h.body_date = true;
                ptr.* = value;
            } else if (equal(key, "content-transfer-encoding")) {
                h.encoding = value;
            } else if (equal(key, "content-type")) {
                h.content = value;
            }
        }
    }
};
fn param(text: Str, key: Str) Str {
    var fields = mem.tokenizeScalar(u8, text, ';');
    while (fields.next()) |field| {
        const sep = mem.indexOfScalar(u8, field, '=') orelse continue;
        if (equal(mem.trim(u8, field[0..sep], " \t"), key)) return mem.trim(u8, field[sep + 1 ..], " \t\"");
    }
    return "";
}
fn body(c: *Ctx, h: Headers, raw: Str, o: Options, depth: usize) !Str {
    if (depth > 8) return error.NestedMime;
    const a = c.gpa;
    const boundary = param(h.content, "boundary");
    if (boundary.len != 0) {
        const marker = try mem.concat(a, u8, &.{ "--", boundary });
        var parts = mem.splitSequence(u8, raw, marker);
        _ = parts.next();
        var output: std.Io.Writer.Allocating = .init(a);
        while (parts.next()) |part| {
            if (starts(part, "--")) break;
            const lines = try patch.split(a, mem.trimStart(u8, part, " \t\r\n"));
            var sub: Headers = .{};
            var i: usize = 0;
            try sub.read(a, lines, &i, false);
            if (starts(sub.content, "text/html")) continue;
            try output.writer.writeAll(try body(c, sub, try mem.join(a, "", lines[i..]), o, depth + 1));
        }
        return output.written();
    }
    const data = if (equal(h.encoding, "quoted-printable")) try qp(a, raw, false) else if (equal(h.encoding, "base64")) try base64(a, raw) else return raw;
    if (mem.indexOf(u8, data, "\r\n") != null) {
        if (o.quoted == .strip) return mem.replaceOwned(u8, a, data, "\r\n", "\n");
        if (o.quoted == .warn) try c.err.writeAll("warning: quoted CRLF detected\n");
    }
    return data;
}
pub const Mail = struct {
    name: Str = "",
    email: Str = "",
    subject: Str = "",
    date: Str = "",
    message: Str = "",
    diff: Str = "",
    info: Str = "",
    fn author(m: *Mail, a: Alloc, line: Str) !void {
        var name = line;
        if (mem.indexOfScalar(u8, line, '<')) |lt| {
            const gt = mem.indexOfScalarPos(u8, line, lt, '>') orelse line.len;
            m.email = line[lt + 1 .. gt];
            name = try mem.concat(a, u8, &.{ line[0..lt], line[@min(gt + 1, line.len)..] });
        } else if (mem.indexOfScalar(u8, line, '@') != null) {
            const end = mem.indexOfScalar(u8, line, ' ') orelse line.len;
            m.email = line[0..end];
            name = mem.trim(u8, line[end..], " ()");
        }
        var unquoted: std.ArrayList(u8) = .empty;
        var escape = false;
        for (name) |ch| {
            if (!escape and ch == '"') continue;
            if (!escape and ch == '\\') {
                escape = true;
                continue;
            }
            try unquoted.append(a, ch);
            escape = false;
        }
        m.name = try squeeze(a, unquoted.items);
        if (starts(m.name, "(") and mem.endsWith(u8, m.name, ")")) m.name = m.name[1 .. m.name.len - 1];
        if (m.name.len == 0) m.name = m.email;
    }
    pub fn parse(c: *Ctx, raw: Str, o: Options) !Mail {
        const a = c.gpa;
        const all = try patch.split(a, mem.trimStart(u8, raw, " \t\n\r"));
        var h: Headers = .{};
        var i: usize = 0;
        try h.read(a, all, &i, false);
        const lines = try patch.split(a, try body(c, h, try mem.join(a, "", all[i..]), o, 0));
        i = 0;
        if (o.scissors) for (lines, 0..) |l, n| {
            if (starts(mem.trimStart(u8, l, " \t"), "-") and (mem.indexOf(u8, l, ">8") != null or mem.indexOf(u8, l, "8<") != null or mem.indexOf(u8, l, ">%") != null or mem.indexOf(u8, l, "%<") != null)) i = n + 1;
        };
        while (i < lines.len and mem.trim(u8, lines[i], " \t\r\n").len == 0) i += 1;
        if (o.inbody) try h.read(a, lines, &i, true);
        var result: Mail = .{};
        var info: std.Io.Writer.Allocating = .init(a);
        if (h.from) |v| {
            try result.author(a, try words(a, v, o.utf));
            try info.writer.print("Author: {s}\nEmail: {s}\n", .{ result.name, result.email });
        }
        if (h.subject) |v| {
            result.subject = try o.subject(a, try words(a, v, o.utf));
            try info.writer.print("Subject: {s}\n", .{result.subject});
        }
        if (h.date) |v| {
            result.date = try squeeze(a, v);
            try info.writer.print("Date: {s}{s}\n", .{ result.date, if (h.body_date) " " else "" });
        }
        try info.writer.writeByte('\n');
        result.info = info.written();
        const begin = i;
        while (i < lines.len) : (i += 1) {
            const l = lines[i];
            if (starts(l, "diff -") or starts(l, "Index: ") or starts(l, "--- ") or eq(mem.trimEnd(u8, l, " \t\r\n"), "---")) break;
        }
        result.message = try mem.join(a, "", lines[begin..i]);
        if (o.utf) result.message = try charset(a, result.message, param(h.content, "charset"));
        if (o.message_id and h.id != null and i < lines.len) result.message = try mem.concat(a, u8, &.{ result.message, "Message-ID: ", h.id.?, "\n" });
        result.diff = try mem.join(a, "", lines[i..]);
        return result;
    }
};
pub fn mailinfo(s: *State, args: Args) !u8 {
    const c = s.ctx;
    var paths: List = .empty;
    var o: Options = .{ .scissors = @import("cmd_index.zig").enabled(s.cfg.get("mailinfo", "scissors"), false) };
    for (args) |arg| {
        if (eq(arg, "-k")) {
            o.keep = .all;
        } else if (eq(arg, "-b")) {
            o.keep = .other;
        } else if (eq(arg, "-u") or starts(arg, "--encoding=")) {
            o.utf = true;
        } else if (eq(arg, "-n")) {
            o.utf = false;
        } else if (eq(arg, "--scissors")) {
            o.scissors = true;
        } else if (eq(arg, "--no-scissors")) {
            o.scissors = false;
        } else if (eq(arg, "--no-inbody-headers")) {
            o.inbody = false;
        } else if (eq(arg, "--message-id") or eq(arg, "-m")) {
            o.message_id = true;
        } else if (starts(arg, "--quoted-cr=")) {
            o.quoted = std.meta.stringToEnum(@TypeOf(o.quoted), arg[12..]) orelse return error.Usage;
        } else if (starts(arg, "-")) return error.Usage else try paths.append(c.gpa, arg);
    }
    if (paths.items.len != 2) return error.Usage;
    const m = try Mail.parse(c, c.readStdin(), o);
    for (paths.items, [_]Str{ m.message, m.diff }) |path, data| {
        if (eq(path, "/dev/null")) continue;
        var lock = try @import("index.zig").Lock.acquire(c.io, try mem.concat(c.gpa, u8, &.{ path, ".lock" }), path);
        defer lock.deinit(c.io);
        try lock.commit(c.io, data);
    }
    try c.out.writeAll(m.info);
    return 0;
}
