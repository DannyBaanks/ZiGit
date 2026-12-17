//! Incremental stream parser. A checkpoint publishes the completed pack and
//! updates its refs together. Queries can see marks before that publication.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const o = @import("object.zig");
const Oid = o.Oid;
const refs = @import("refs.zig");
const tr = @import("transport.zig");
const fmt = tr.fmt;
const eq = tr.eq;
const starts = tr.starts;
const Str = []const u8;
const idx = @import("index.zig");
const ci = @import("cmd_index.zig");
const commit = @import("commit.zig");
const State = @import("export_fast.zig").State;
const number = std.fmt.parseInt;

const Import = struct {
    s: *State,
    input: *Io.Reader,
    saved: ?Str = null,
    refs_map: std.StringArrayHashMapUnmanaged(Oid) = .empty,
    force: bool = false,
    need_done: bool = false,
    dates: Str = "raw",
    began: bool = false,
    allow_features: bool = false,
    explicit_marks: bool = false,
    feature_marks: bool = false,
    relative: bool = false,
    response: *Io.Writer,

    fn line(p: *Import) !?Str {
        if (p.saved) |text| {
            p.saved = null;
            return text;
        }
        while (try p.input.takeDelimiter('\n')) |text| {
            if (!starts(text, "#")) return try p.s.c.gpa.dupe(u8, text);
        }
        return null;
    }
    fn field(p: *Import, prefix: Str) !?Str {
        const text = try p.line() orelse return null;
        if (starts(text, prefix)) return text[prefix.len..];
        p.saved = text;
        return null;
    }
    fn required(p: *Import, prefix: Str) !Str {
        return try p.field(prefix) orelse error.MissingField;
    }
    fn data(p: *Import) ![]u8 {
        const a = p.s.c.gpa;
        const spec = try p.required("data ");
        if (starts(spec, "<<")) {
            var out: Io.Writer.Allocating = .init(a);
            while (try p.input.takeDelimiter('\n')) |text| {
                if (eq(text, spec[2..])) {
                    if ((p.input.peekByte() catch 0) == '\n') p.input.toss(1);
                    return out.written();
                }
                try out.writer.print("{s}\n", .{text});
            }
            return error.Truncated;
        }
        const n = try number(usize, spec, 10);
        var bytes: std.ArrayList(u8) = .empty;
        var buf: [16384]u8 = undefined;
        while (bytes.items.len < n) {
            const part = buf[0..@min(buf.len, n - bytes.items.len)];
            try p.input.readSliceAll(part);
            try bytes.appendSlice(a, part);
        }
        if ((p.input.peekByte() catch 0) == '\n') p.input.toss(1);
        return bytes.items;
    }
    fn nextMark(p: *Import) !?u64 {
        const n = if (try p.field("mark :")) |m| try number(u64, m, 10) else null;
        _ = try p.field("original-oid ");
        return n;
    }
    fn resolve(p: *Import, ref: Str) !Oid {
        if (starts(ref, ":")) return p.s.marks.get(number(u64, ref[1..], 10) catch p.s.c.die("Expected space after mark: {s}", .{ref})) orelse error.UndefinedMark;
        return p.refs_map.get(ref) orelse try refs.resolve(p.s.r, ref, null);
    }
    fn peel(p: *Import, raw: Oid, want: o.Kind) !Oid {
        var id = raw;
        for (0..64) |_| {
            const obj = try p.s.read(id);
            if (obj.kind == want) return id;
            const key: Str = switch (obj.kind) {
                .tag => "object ",
                .commit => if (want == .tree) "tree " else return error.WrongType,
                else => return error.WrongType,
            };
            if (!starts(obj.data, key)) return error.BadHeader;
            id = try Oid.parseHex(id.algo, mem.sliceTo(obj.data[key.len..], '\n'));
        }
        return error.TooDeep;
    }
    fn ident(p: *Import, text: Str) !commit.Ident {
        const c = p.s.c;
        const lt = mem.indexOfScalar(u8, text, '<') orelse return error.BadIdent;
        if (lt > 0 and text[lt - 1] != ' ') return error.BadIdent;
        var who = try @import("log.zig").identity(text);
        if (eq(p.dates, "now")) {
            if (!eq(who.date, "now")) return error.BadDate;
            who.date = fmt(c, "{d} +0000", .{@import("log_date.zig").now(c)});
        } else if (eq(p.dates, "rfc2822")) {
            const zone = mem.lastIndexOfScalar(u8, who.date, ' ') orelse return error.BadDate;
            who.date = fmt(c, "{d} {s}", .{ try @import("export_bundle.zig").date(c, who.date), who.date[zone + 1 ..] });
        } else if (!eq(p.dates, "raw-permissive")) {
            var buf: [64]u8 = undefined;
            who.date = try c.gpa.dupe(u8, try commit.parseRawDate(who.date, &buf));
            if (try number(i32, who.date[who.date.len - 5 ..], 10) > 1400) return error.BadDate;
        }
        return who;
    }
    fn change(p: *Import, name: Str, id: Oid) !void {
        if (!starts(name, "refs/") or !refs.valid(name, false, false)) return error.BadRef;
        try p.refs_map.put(p.s.c.gpa, name, id);
    }
    fn publish(p: *Import) !void {
        const s = p.s;
        const c = s.c;
        var store = refs.Store{ .repo = s.r };
        var updates: std.ArrayList(refs.Update) = .empty;
        const zero = Oid{ .algo = s.r.algo };
        for (p.refs_map.keys(), p.refs_map.values()) |name, id| {
            const old = (try store.follow(name)).value.oid orelse zero;
            if (!old.eql(id)) try updates.append(c.gpa, .{ .name = name, .new = id, .old = old });
        }
        var src: ?@import("pack_stream.zig").Source = null;
        defer if (src) |source| source.close();
        if (s.objects.count() != 0) {
            src = try .spool(c.io, s.r.commonDir(), s.r.algo);
            var buf: [65536]u8 = undefined;
            var output = src.?.file.writer(c.io, &buf);
            try @import("pack_write.zig").sendObjects(s.r, s.objects.keys(), s.objects.values(), .{ .ofs = true }, &output.interface);
            try output.interface.flush();
        }
        if (src != null or updates.items.len != 0) try tr.install(c, s.r, src, updates.items, &.{}, !p.force, "fast-import", null);
        s.objects.clearRetainingCapacity();
        try s.save();
    }
    fn tag(p: *Import, name: Str) !void {
        const c = p.s.c;
        const n = try p.nextMark();
        const id = try p.resolve(try p.required("from "));
        _ = try p.field("original-oid ");
        var out: Io.Writer.Allocating = .init(c.gpa);
        try out.writer.print("object {x}\ntype {t}\ntag {s}\n", .{ id.bytes(), (try p.s.read(id)).kind, name });
        if (try p.field("tagger ")) |text| {
            const who = try p.ident(text);
            try out.writer.print("tagger {s} <{s}> {s}\n", .{ who.name, who.email, who.date });
        }
        try out.writer.writeByte('\n');
        try out.writer.writeAll(try p.data());
        const tagged = try p.s.put(.tag, out.written());
        if (n) |m| try p.s.mark(m, tagged);
        try p.change(fmt(c, "refs/tags/{s}", .{name}), tagged);
    }

    fn query(p: *Import, text: Str, current: ?*idx.Index) !bool {
        const c = p.s.c;
        const w = p.response;
        if (starts(text, "get-mark ")) {
            const id = try p.resolve(text[9..]);
            try w.print("{x}\n", .{id.bytes()});
        } else if (starts(text, "cat-blob ")) {
            const id = try p.resolve(text[9..]);
            if (p.s.read(id)) |obj| {
                if (obj.kind != .blob) return error.NotBlob;
                try w.print("{x} blob {d}\n{s}\n", .{ id.bytes(), obj.data.len, obj.data });
            } else |err| {
                if (err != error.MissingObject) return err;
                try w.print("{x} missing\n", .{id.bytes()});
            }
        } else if (starts(text, "ls ")) {
            var rest = text[3..];
            var file: ?@import("tree.zig").Entry = null;
            var root: Oid = undefined;
            if (starts(rest, "\"")) {
                root = try p.s.build((current orelse return error.NoTree).entries.items, 0);
            } else {
                const ref = try word(&rest);
                if (!starts(ref, ":") and ref.len > p.s.r.algo.hexLen()) p.s.c.die("Expected space after tree-ish: {s}", .{ref});
                root = try p.peel(try p.resolve(ref), .tree);
            }
            const path = try ci.unquote(c.gpa, rest);
            if (mem.endsWith(u8, path, "/")) return error.BadPath;
            if (path.len == 0) file = .{ .name = "", .oid = root, .mode = 0o40000 } else {
                var parts = mem.splitScalar(u8, path, '/');
                while (parts.next()) |part| {
                    file = null;
                    const obj = try p.s.read(root);
                    if (obj.kind != .tree) break;
                    var it = @import("tree.zig").iterate(root.algo, obj.data);
                    while (try it.next()) |e| if (eq(e.name, part)) {
                        file = e;
                        root = e.oid;
                        break;
                    };
                    if (file == null) break;
                }
            }
            if (file) |e| try w.print("{o:0>6} {s} {x}\t", .{ e.mode, e.kindName(), e.oid.bytes() }) else try w.writeAll("missing ");
            try ci.quoted(w, path, true);
            try w.writeByte('\n');
        } else return false;
        try w.flush();
        return true;
    }
    fn modify(p: *Import, list: *idx.Index, text: Str) !void {
        const a = p.s.c.gpa;
        var rest = text[2..];
        if (text[0] == 'D') {
            remove(list, try ci.unquote(a, rest));
            return;
        }
        if (text[0] == 'M') {
            var mode = try number(u32, try word(&rest), 8);
            if (mode == 0o644 or mode == 0o755) mode |= 0o100000;
            const ref = try word(&rest);
            const path = try ci.unquote(a, rest);
            if (path.len > 0 and !idx.validPath(path, mode)) return error.InvalidPath;
            if (mode == 0o160000 and eq(ref, "inline")) return error.BadGitlink;
            if (starts(ref, "inline") and !eq(ref, "inline")) p.s.c.die("Invalid dataref: {s}", .{ref});
            if (!starts(ref, ":") and ref.len > p.s.r.algo.hexLen()) p.s.c.die("Expected space after SHA1: {s}", .{ref});
            const id = if (eq(ref, "inline")) try p.s.put(.blob, try p.data()) else try p.resolve(ref);
            if (path.len == 0) list.* = .{} else remove(list, path);
            if (mode == 0o40000) {
                if (!id.eql(Oid{ .algo = id.algo })) try p.s.flatten(list, id, if (path.len == 0) "" else fmt(p.s.c, "{s}/", .{path}), 0);
            } else {
                if (path.len == 0) return error.BadPath;
                switch (mode) {
                    0o100644, 0o100755, 0o120000 => if ((try p.s.read(id)).kind != .blob) return error.NotBlob,
                    0o160000 => if (starts(ref, ":") and (try p.s.read(id)).kind != .commit) return error.BadGitlink,
                    else => return error.BadMode,
                }
                for (path, 0..) |ch, i| if (ch == '/') {
                    _ = list.remove(path[0..i]);
                };
                try list.put(a, .{ .path = path, .oid = id, .stat = .{ .mode = mode } });
            }
            return;
        }
        const source = try ci.unquote(a, try word(&rest));
        const dest = try ci.unquote(a, rest);
        var copies: std.ArrayList(idx.Entry) = .empty;
        for (list.entries.items) |e| if (under(e.path, source)) {
            var copy = e;
            const tail = mem.trimStart(u8, e.path[source.len..], "/");
            copy.path = if (tail.len == 0) dest else if (dest.len == 0) tail else fmt(p.s.c, "{s}/{s}", .{ dest, tail });
            if (!idx.validPath(copy.path, copy.stat.mode)) return error.BadPath;
            try copies.append(a, copy);
        };
        if (copies.items.len == 0) return error.NoSource;
        if (text[0] == 'R') remove(list, source);
        remove(list, dest);
        for (copies.items) |e| try list.put(a, e);
    }

    fn record(p: *Import, name: Str) !void {
        const s = p.s;
        const a = s.c.gpa;
        const n = try p.nextMark();
        const author = if (try p.field("author ")) |v| try p.ident(v) else null;
        const who = try p.ident(try p.required("committer "));
        const encoding = try p.field("encoding ");
        const msg = try p.data();
        var parents: std.ArrayList(Oid) = .empty;
        var files = idx.Index{};
        const from = try p.field("from ");
        if (from != null and eq(from.?, name)) return error.SelfReference;
        const base = if (from) |v| try p.resolve(v) else p.refs_map.get(name);
        if (base) |id| if (!id.eql(Oid{ .algo = id.algo })) {
            try parents.append(a, try p.peel(id, .commit));
            try s.flatten(&files, try p.peel(id, .tree), "", 0);
        };
        while (try p.field("merge ")) |v| try parents.append(a, try p.peel(try p.resolve(v), .commit));
        while (try p.line()) |text| {
            if (text.len == 0) break;
            if (eq(text, "deleteall")) files = .{} else if (text.len >= 2 and text[1] == ' ' and mem.indexOfScalar(u8, "MDCR", text[0]) != null) {
                try p.modify(&files, text);
            } else if (starts(text, "get-mark ") or !try p.query(text, &files)) {
                p.saved = text;
                break;
            }
        }
        const root = try s.build(files.entries.items, 0);
        var raw = try commit.build(a, root, parents.items, author orelse who, who, msg);
        if (encoding) |enc| {
            const split = raw.len - msg.len - 1;
            raw = try mem.concat(a, u8, &.{ raw[0..split], "encoding ", enc, "\n", raw[split..] });
        }
        const id = try s.put(.commit, raw);
        if (n) |m| try s.mark(m, id);
        try p.change(name, id);
    }
    fn option(p: *Import, arg: Str, stream: bool) !void {
        if (eq(arg, "relative-marks") or eq(arg, "no-relative-marks")) {
            p.relative = eq(arg, "relative-marks");
            return;
        }
        if (stream and starts(arg, "export-marks=") and p.s.output != null) return;
        if (starts(arg, "import-marks=") or starts(arg, "import-marks-if-exists=")) {
            if (stream and p.explicit_marks) return;
            if (stream and p.feature_marks) return error.MultipleMarks;
            if (stream) p.feature_marks = true else p.explicit_marks = true;
        }
        if (starts(arg, "depth=")) {
            _ = try number(u32, arg[6..], 10);
            return;
        }
        if (p.relative and (starts(arg, "import-marks") or starts(arg, "export-marks="))) {
            if (stream and !p.allow_features) return error.UnsupportedOption;
            const key = mem.sliceTo(arg, '=');
            if (key.len == arg.len) return error.BadMarks;
            const path = arg[key.len + 1 ..];
            if (!std.fs.path.isAbsolute(path)) {
                if (!try p.s.options(fmt(p.s.c, "{s}={s}/info/fast-import/{s}", .{ key, p.s.r.path, path }))) return error.UnsupportedOption;
                return;
            }
        }
        if (eq(arg, "force")) {
            p.force = true;
        } else if (eq(arg, "quiet") or eq(arg, "stats") or starts(arg, "big-file-threshold=") or starts(arg, "max-pack-size=")) {
            return;
        } else if (eq(arg, "done")) {
            p.need_done = true;
        } else if (eq(arg, "allow-unsafe-features") and !stream) {
            p.allow_features = true;
        } else if (starts(arg, "date-format=")) {
            p.dates = arg[12..];
            for ([_]Str{ "raw", "raw-permissive", "rfc2822", "now" }) |v| if (eq(v, p.dates)) return;
            return error.BadDateFormat;
        } else if (eq(arg, "ls") or eq(arg, "cat-blob") or eq(arg, "get-mark") or eq(arg, "alias")) return else if ((stream and !p.allow_features) or !try p.s.options(arg)) return error.UnsupportedOption;
    }
    fn parse(p: *Import) !void {
        while (try p.line()) |text| {
            if (text.len == 0) continue;
            if (eq(text, "done")) {
                p.need_done = false;
                break;
            }
            if (starts(text, "feature ") or starts(text, "option ")) {
                if (p.began) return error.LateOption;
                if (starts(text, "feature ")) try p.option(text[8..], true) else if (starts(text, "option git ")) try p.option(text[11..], true);
                continue;
            }
            p.began = true;
            if (eq(text, "blob")) {
                const n = try p.nextMark();
                const id = try p.s.put(.blob, try p.data());
                if (n) |m| try p.s.mark(m, id);
            } else if (starts(text, "commit ")) try p.record(text[7..]) else if (starts(text, "tag ")) try p.tag(text[4..]) else if (starts(text, "reset ")) {
                if (try p.field("from ")) |v| try p.change(text[6..], try p.resolve(v)) else {
                    _ = p.refs_map.orderedRemove(text[6..]);
                }
            } else if (eq(text, "alias")) {
                const n = try p.nextMark() orelse return error.MissingMark;
                try p.s.mark(n, try p.resolve(try p.required("to ")));
            } else if (eq(text, "checkpoint")) try p.publish() else if (starts(text, "progress ")) {
                try p.s.c.out.print("{s}\n", .{text});
                try p.s.c.out.flush();
            } else if (!try p.query(text, null)) p.s.c.die("Unsupported command: {s}", .{text});
        }
        if (p.need_done) return error.MissingDone;
        try p.publish();
    }
};

fn word(rest: *Str) !Str {
    var quoted = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const ch = rest.*[i];
        if (ch == ' ' and !quoted) {
            const part = rest.*[0..i];
            rest.* = rest.*[i + 1 ..];
            return part;
        }
        if (ch == '"') quoted = !quoted;
        if (ch == '\\' and quoted) i += 1;
    }
    return error.MissingArgument;
}
fn under(path: Str, prefix: Str) bool {
    return prefix.len == 0 or eq(path, prefix) or (starts(path, prefix) and path[prefix.len] == '/');
}
fn remove(list: *idx.Index, path: Str) void {
    var i: usize = 0;
    for (list.entries.items) |e| {
        if (under(e.path, path)) continue;
        list.entries.items[i] = e;
        i += 1;
    }
    list.entries.items.len = i;
}
pub fn run(s: *State, args: []const [:0]const u8) !void {
    var buf: [65536]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(s.c.io, &buf);
    var p = Import{ .s = s, .input = &input.interface, .response = s.c.out };
    var output: Io.File.Writer = undefined;
    var obuf: [4096]u8 = undefined;
    for (args) |arg| {
        if (starts(arg, "--cat-blob-fd=") and @import("builtin").os.tag == .linux) {
            const fd = try number(u31, arg[14..], 10);
            const file = Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
            output = file.writerStreaming(s.c.io, &obuf);
            p.response = &output.interface;
        } else if (starts(arg, "--")) try p.option(arg[2..], false) else return error.Usage;
    }
    try p.parse();
}
