//! Collect non-merge commits in mail order. The diff and rename machinery
//! sees the same index pairs for letters and for the aggregate cover stat.
const std = @import("std");
const mem = std.mem;
const ci = @import("cmd_index.zig");
const State = ci.State;
const Str = []const u8;
const eq = @import("patch.zig").eq;
const starts = @import("patch.zig").starts;
const log = @import("log.zig");
const refs = @import("refs.zig");
const history = @import("history.zig");
const merge = @import("merge.zig");
const branch = @import("checkout_branch.zig");
const fmt = branch.fmt;
const Oid = @import("object.zig").Oid;
const Ident = @import("commit.zig").Ident;
const Writer = std.Io.Writer;
const List = std.ArrayList(Str);
const Records = []const *const log.Record;
const option = @import("cmd_patch.zig").option;
fn high(text: Str) bool {
    for (text) |c| if (c >= 128) return true;
    return false;
}
fn encoded(w: *Writer, text: Str, encode: bool) !void {
    if (!encode or !high(text)) return w.writeAll(text);
    try w.writeAll("=?UTF-8?q?");
    for (text) |ch| {
        if (ch <= 32 or ch >= 127 or ch == '=' or ch == '?' or ch == '_') try w.print("={X:0>2}", .{ch}) else try w.writeByte(ch);
    }
    try w.writeAll("?=");
}
fn safeName(s: *State, text: Str) !Str {
    var list: std.ArrayList(u8) = .empty;
    var dash = false;
    for (text) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.') {
            if (dash and list.items.len > 0) try list.append(s.ctx.gpa, '-');
            dash = false;
            if (ch == '.' and list.items.len > 0 and list.items[list.items.len - 1] == '.') continue;
            try list.append(s.ctx.gpa, ch);
        } else dash = true;
    }
    return mem.trimEnd(u8, list.items, ".-");
}
const Options = struct {
    stdout: bool = false,
    dir: Str = "",
    prefix: Str = "PATCH",
    suffix: Str = ".patch",
    signature: Str = "2.43.0",
    cover: bool = false,
    numbered: ?bool = null,
    keep: bool = false,
    signoff: bool = false,
    zero: bool = false,
    quiet: bool = false,
    numbered_files: bool = false,
    stat: bool = true,
    ignore_upstream: bool = false,
    encode: bool = true,
    first: usize = 1,
    version: Str = "",
    range_diff: ?Str = null,
    max: usize = 64,
    rfc: bool = false,
    force_from: bool = false,
    signature_file: ?Str = null,
    prerequisites: List = .empty,
    base: ?Oid = null,
    from: ?Str = null,
    to: List = .empty,
    cc: List = .empty,
    fields: List = .empty,
    fn addHeader(o: *Options, s: *State, raw: Str) !void {
        const h = mem.trimEnd(u8, raw, "\r\n");
        if (h.len >= 3 and std.ascii.eqlIgnoreCase(h[0..3], "to:")) return o.to.append(s.ctx.gpa, mem.trimStart(u8, h[3..], " "));
        if (h.len >= 3 and std.ascii.eqlIgnoreCase(h[0..3], "cc:")) return o.cc.append(s.ctx.gpa, mem.trimStart(u8, h[3..], " "));
        try o.fields.append(s.ctx.gpa, h);
    }
    fn deliver(o: Options, s: *State, n: usize, subj: Str, data: Str) !void {
        const c = s.ctx;
        if (o.stdout) return c.out.writeAll(data);
        const slug = if (n == 0) "cover-letter" else try safeName(s, subj);
        const stem = fmt(s, "{s}{d:0>4}-", .{ if (o.version.len != 0) fmt(s, "v{s}-", .{o.version}) else "", n });
        const name = if (o.numbered_files) fmt(s, "{d}", .{n}) else fmt(s, "{s}{s}{s}", .{ stem, slug[0..@min(slug.len, o.max -| (stem.len + o.suffix.len + 1))], o.suffix });
        const path = if (o.dir.len == 0) name else try std.fs.path.join(c.gpa, &.{ o.dir, name });
        var lock = try @import("index.zig").Lock.acquire(c.io, fmt(s, "{s}.lock", .{path}), path);
        defer lock.deinit(c.io);
        try lock.commit(c.io, data);
        if (!o.quiet) try c.out.print("{s}\n", .{path});
    }
    fn letter(o: Options, s: *State, records: Records, rec: *const log.Record, n: usize, cover: bool, first: bool) !void {
        const c = s.ctx;
        var buf: Writer.Allocating = .init(c.gpa);
        const w = &buf.writer;
        const sender = if (cover or o.signoff or o.from != null) (try @import("commit_ident.zig").resolve(c, &s.cfg, "COMMITTER", null, null)).ident else rec.author;
        const author = if (cover) sender else rec.author;
        const who = if (o.from) |id| if (id.len == 0) sender else try log.identity(id) else author;
        const message = if (o.signoff and !cover) try @import("cmd_commit.zig").signoff(c.gpa, rec.message, sender) else rec.message;
        const parts = try log.Message.parse(c.gpa, message);
        const subject = if (cover) "*** SUBJECT HERE ***" else parts.subject;
        const total = records.len + o.first - 1;
        if (!cover and !first and o.stdout) try w.writeByte('\n');
        try w.print("From {s} Mon Sep 17 00:00:00 2001\nFrom: ", .{merge.hex(s, if (o.zero) Oid{ .algo = s.repo.algo } else rec.oid)});
        try encoded(w, who.name, o.encode);
        try w.print(" <{s}>\nDate: {s}\nSubject: ", .{ who.email, try @import("log_date.zig").format(c, author.date, .rfc) });
        if (!o.keep and (o.prefix.len != 0 or (o.numbered orelse (o.cover or records.len > 1)))) {
            try w.print("[{s}", .{o.prefix});
            if (o.version.len != 0) try w.print(" v{s}", .{o.version});
            if (o.numbered orelse (o.cover or records.len > 1)) {
                const num = fmt(s, "{d}", .{n});
                if (o.prefix.len != 0) try w.writeByte(' ');
                try w.splatByteAll('0', fmt(s, "{d}", .{total}).len -| num.len);
                try w.print("{s}/{d}", .{ num, total });
            }
            try w.writeAll("] ");
        }
        try encoded(w, subject, o.encode);
        try w.writeByte('\n');
        if (high(message) or high(who.name)) try w.writeAll("MIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: 8bit\n");
        for (o.fields.items) |field| try w.print("{s}\n", .{field});
        if (o.to.items.len != 0) try w.print("To: {s}\n", .{try mem.join(c.gpa, ",\n    ", o.to.items)});
        if (o.cc.items.len != 0) try w.print("Cc: {s}\n", .{try mem.join(c.gpa, ",\n    ", o.cc.items)});
        try w.writeByte('\n');
        if ((!cover and o.force_from) or !eq(who.name, author.name) or !eq(who.email, author.email)) try w.print("From: {s} <{s}>\n\n", .{ author.name, author.email });
        const begin = if (cover) records[0] else rec;
        const before = try merge.tree(s, if (begin.parents.len == 0) null else begin.parents[0]);
        const after = try merge.tree(s, rec.oid);
        if (cover) {
            try w.writeAll("*** BLURB HERE ***\n\n");
            var authors: std.StringArrayHashMapUnmanaged(List) = .empty;
            for (records) |r| {
                const group = try authors.getOrPut(c.gpa, r.author.name);
                if (!group.found_existing) group.value_ptr.* = .empty;
                try group.value_ptr.append(c.gpa, (try log.Message.parse(c.gpa, r.message)).subject);
            }
            for (authors.keys(), authors.values()) |name, subjects| {
                try w.print("{s} ({d}):\n", .{ name, subjects.items.len });
                for (subjects.items) |subj| try w.print("  {s}\n", .{subj});
                try w.writeByte('\n');
            }
            try merge.display(s, before, after, w, .{ .stat = true, .summary = true });
            try w.writeByte('\n');
            if (o.range_diff) |prev| try @import("merge2_range.zig").commentary(s, w, prev, o.version, records);
        } else {
            try w.writeAll(parts.body);
            if (parts.body.len != 0 and !mem.endsWith(u8, parts.body, "\n")) try w.writeByte('\n');
            if (!try merge.equal(s, before, after)) {
                try w.writeAll(if (o.stat) "---\n" else "\n");
                if (!o.cover and first) if (o.range_diff) |prev| {
                    try @import("merge2_range.zig").commentary(s, w, prev, o.version, records);
                    try w.writeByte('\n');
                };
                try merge.display(s, before, after, w, .{ .stat = o.stat, .summary = o.stat, .patch = true });
            }
        }
        if ((cover or (!o.cover and first)) and o.base != null) try w.print("\nbase-commit: {s}\n", .{merge.hex(s, o.base.?)});
        if (cover or (!o.cover and first)) for (o.prerequisites.items) |id| try w.print("prerequisite-patch-id: {s}\n", .{id});
        if (o.signature.len > 0) try w.print("-- \n{s}\n\n", .{mem.trimEnd(u8, o.signature, "\n")});
        try o.deliver(s, n, subject, buf.written());
    }
};
fn patchId(s: *State, rec: *const log.Record) !?[20]u8 {
    var patch: Writer.Allocating = .init(s.ctx.gpa);
    try merge.display(s, try merge.tree(s, if (rec.parents.len == 0) null else rec.parents[0]), try merge.tree(s, rec.oid), &patch.writer, .{ .patch = true });
    return @import("patch_id.zig").stable(patch.written());
}
pub fn run(s: *State, args: []const [:0]const u8) !u8 {
    const c = s.ctx;
    var o: Options = .{};
    o.signature = s.cfg.get("format", "signature") orelse o.signature;
    o.prefix = s.cfg.get("format", "subjectprefix") orelse o.prefix;
    o.suffix = s.cfg.get("format", "suffix") orelse o.suffix;
    o.dir = s.cfg.get("format", "outputdirectory") orelse "";
    o.encode = ci.enabled(s.cfg.get("format", "encodeemailheaders"), true);
    o.force_from = ci.enabled(s.cfg.get("format", "forceinbodyfrom"), false);
    if (s.cfg.get("format", "signature") == null) o.signature_file = s.cfg.get("format", "signaturefile");
    if (s.cfg.get("format", "filenamemaxlength")) |v| o.max = try std.fmt.parseInt(u32, v, 10);
    var explicit_dir = false;
    for (s.cfg.entries.items) |e| {
        if (!eq(e.section, "format")) continue;
        if (eq(e.key, "to")) try o.to.append(c.gpa, e.value);
        if (eq(e.key, "cc")) try o.cc.append(c.gpa, e.value);
        if (eq(e.key, "headers")) try o.addHeader(s, e.value);
        if (eq(e.key, "from")) o.from = if (@import("config.zig").boolWord(e.value)) |b| if (b) "" else null else e.value;
    }
    var revs: List = .empty;
    var count: ?usize = null;
    var root = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--stdout")) {
            o.stdout = true;
        } else if (eq(arg, "--cover-letter")) {
            o.cover = true;
        } else if (eq(arg, "--no-cover-letter")) {
            o.cover = false;
        } else if (eq(arg, "--numbered") or eq(arg, "-n")) {
            o.numbered = true;
        } else if (eq(arg, "--no-numbered") or eq(arg, "-N")) {
            o.numbered = false;
        } else if (eq(arg, "--numbered-files")) {
            o.numbered_files = true;
        } else if (eq(arg, "--signoff") or eq(arg, "-s")) {
            o.signoff = true;
        } else if (eq(arg, "--zero-commit")) {
            o.zero = true;
        } else if (eq(arg, "--keep-subject") or eq(arg, "-k")) {
            o.keep = true;
        } else if (eq(arg, "--quiet") or eq(arg, "-q")) {
            o.quiet = true;
        } else if (eq(arg, "--root")) {
            root = true;
        } else if (eq(arg, "--always")) {
            continue;
        } else if (eq(arg, "--ignore-if-in-upstream")) {
            o.ignore_upstream = true;
        } else if (eq(arg, "--no-stat") or eq(arg, "-p") or eq(arg, "--patch")) {
            o.stat = false;
        } else if (eq(arg, "--stat")) {
            o.stat = true;
        } else if (eq(arg, "--no-signature")) {
            o.signature = "";
            o.signature_file = null;
        } else if (eq(arg, "--no-encode-email-headers")) {
            o.encode = false;
        } else if (eq(arg, "--encode-email-headers")) {
            o.encode = true;
        } else if (eq(arg, "--no-from")) {
            o.from = null;
        } else if (eq(arg, "--from")) {
            o.from = "";
        } else if (eq(arg, "--no-to")) {
            o.to.clearRetainingCapacity();
        } else if (eq(arg, "--no-cc")) {
            o.cc.clearRetainingCapacity();
        } else if (eq(arg, "--no-add-header")) {
            o.to.clearRetainingCapacity();
            o.cc.clearRetainingCapacity();
            o.fields.clearRetainingCapacity();
        } else if (eq(arg, "--force-in-body-from")) {
            o.force_from = true;
        } else if (eq(arg, "--no-force-in-body-from")) {
            o.force_from = false;
        } else if (try option(args, &i, "--signature-file")) |v| {
            o.signature_file = v;
        } else if (eq(arg, "--default-prefix") or eq(arg, "--no-base")) {
            continue;
        } else if (eq(arg, "--rfc")) {
            o.rfc = true;
        } else if (eq(arg, "--no-thread") or eq(arg, "--no-binary") or eq(arg, "--binary") or eq(arg, "--no-merges")) {
            continue;
        } else if (try option(args, &i, "-o") orelse try option(args, &i, "--output-directory")) |v| {
            o.dir = v;
            explicit_dir = true;
        } else if (try option(args, &i, "--subject-prefix")) |v| {
            o.prefix = v;
        } else if (try option(args, &i, "--signature")) |v| {
            o.signature = v;
            o.signature_file = null;
        } else if (try option(args, &i, "--suffix")) |v| {
            o.suffix = v;
        } else if (try option(args, &i, "--base")) |v| {
            o.base = try branch.commit(s, v);
        } else if (try option(args, &i, "--from")) |v| {
            o.from = v;
        } else if (try option(args, &i, "--to")) |v| {
            try o.to.append(c.gpa, v);
        } else if (try option(args, &i, "--cc")) |v| {
            try o.cc.append(c.gpa, v);
        } else if (try option(args, &i, "--add-header")) |v| {
            try o.addHeader(s, v);
        } else if (eq(arg, "--no-notes")) {
            continue;
        } else if (try option(args, &i, "--range-diff")) |v| {
            o.range_diff = v;
        } else if (try option(args, &i, "-v") orelse try option(args, &i, "--reroll-count")) |v| {
            if (mem.indexOfScalar(u8, v, '/') != null) return error.Usage;
            o.version = v;
        } else if (try option(args, &i, "--start-number")) |v| {
            o.first = @max(1, try std.fmt.parseInt(u32, v, 10));
        } else if (try option(args, &i, "--filename-max-length")) |v| {
            o.max = try std.fmt.parseInt(u32, v, 10);
        } else if (try option(args, &i, "--max-count")) |v| {
            count = try std.fmt.parseInt(u32, v, 10);
        } else if (arg.len >= 2 and arg[0] == '-' and std.ascii.isDigit(arg[1])) {
            count = try std.fmt.parseInt(u32, arg[1..], 10);
        } else if (starts(arg, "-")) {
            c.usage("git format-patch [<options>] [<since> | <revision-range>]");
        } else try revs.append(c.gpa, arg);
    }
    if (mem.indexOfScalar(u8, o.suffix, '/') != null) return error.Usage;
    if (o.rfc) o.prefix = fmt(s, "RFC {s}", .{o.prefix});
    if (o.signature_file) |path| o.signature = try std.Io.Dir.cwd().readFileAlloc(c.io, path, c.gpa, .unlimited);
    if (o.stdout and explicit_dir) c.die("options '--stdout' and '--output-directory' cannot be used together", .{});
    if (o.keep and o.numbered == true) c.die("options '-n' and '-k' cannot be used together", .{});
    if (!o.stdout and o.dir.len != 0) try std.Io.Dir.cwd().createDirPath(c.io, o.dir);
    if (revs.items.len == 0) try revs.append(c.gpa, "HEAD");
    var store = refs.Store{ .repo = s.repo };
    var set: history.Set = .{ .store = &store, .err = c.err };
    for (revs.items) |rev| try set.parse(rev);
    var walker = log.Walker{ .repo = s.repo };
    if (set.tips.items.len == 1 and count == null and !root) {
        try walker.exclude(try refs.peel(s.repo, set.tips.items[0].id, .commit));
        try walker.include(try branch.commit(s, "HEAD"));
    } else for (set.tips.items) |tip| {
        const id = try refs.peel(s.repo, tip.id, .commit);
        if (tip.negative) try walker.exclude(id) else try walker.include(id);
    }
    var skip: std.AutoHashMapUnmanaged([20]u8, void) = .empty;
    if (o.ignore_upstream) {
        var inverse = log.Walker{ .repo = s.repo };
        if (set.tips.items.len == 1 and !root and count == null) {
            try inverse.include(try refs.peel(s.repo, set.tips.items[0].id, .commit));
            try inverse.exclude(try branch.commit(s, "HEAD"));
        } else for (set.tips.items) |tip| {
            const id = try refs.peel(s.repo, tip.id, .commit);
            if (tip.negative) try inverse.include(id) else try inverse.exclude(id);
        }
        for (try inverse.walk(.{ .merges = false })) |rec| if (try patchId(s, rec)) |key| try skip.put(c.gpa, key, {});
    }
    var series: std.ArrayList(*const log.Record) = .empty;
    for (try walker.walk(.{ .reverse = true, .limit = count orelse std.math.maxInt(usize), .merges = false, .order = .topo })) |rec| {
        if (o.base) |id| if (id.eql(rec.oid)) c.die("base commit shouldn't be in revision list", .{});
        if (skip.count() != 0) if (try patchId(s, rec)) |key| if (skip.contains(key)) continue;
        try series.append(c.gpa, rec);
    }
    if (series.items.len == 0) return 0;
    if (o.base) |base| {
        const begin = series.items[0];
        if (begin.parents.len == 0) c.die("base commit should be the ancestor of revision list", .{});
        const parent = begin.parents[0];
        const bases = try @import("merge_base.zig").bases(s.repo, &.{ base, parent }, .normal);
        if (bases.len != 1 or !bases[0].eql(base)) c.die("base commit should be the ancestor of revision list", .{});
        var prereq = log.Walker{ .repo = s.repo };
        try prereq.include(parent);
        try prereq.exclude(base);
        for (try prereq.walk(.{ .reverse = true, .merges = false })) |rec| {
            if (try patchId(s, rec)) |id| try o.prerequisites.append(c.gpa, fmt(s, "{x}", .{&id}));
        }
    }
    if (o.cover) try o.letter(s, series.items, series.getLast(), 0, true, true);
    for (series.items, 0..) |rec, n| try o.letter(s, series.items, rec, o.first + n, false, n == 0);
    return 0;
}
