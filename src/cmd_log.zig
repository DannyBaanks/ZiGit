const std = @import("std");
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const Oid = @import("object.zig").Oid;
const refs = @import("refs.zig");
const display_mod = @import("history_show.zig");
const hist = @import("history.zig");
const log = @import("log.zig");
const dates = @import("log_date.zig");
const Str = []const u8;
const Format = enum { ids, medium, oneline, short, full, fuller, raw, email, reference, custom };
const Decorate = enum { no, short, full };

fn eq(x: Str, y: Str) bool {
    return mem.eql(u8, x, y);
}
fn starts(x: Str, p: Str) bool {
    return mem.startsWith(u8, x, p);
}
fn strip(name: Str) Str {
    for ([_]Str{ "refs/heads/", "refs/remotes/", "refs/tags/", "refs/" }) |prefix| if (starts(name, prefix)) return name[prefix.len..];
    return name;
}

pub fn show(ctx: *Ctx, args: []const [:0]const u8) void {
    var repo = ctx.openRepo();
    var c = Command{ .ctx = ctx, .store = .{ .repo = &repo }, .walker = .{ .repo = &repo }, .list = false, .format = .medium, .showing = true };
    c.execute(args) catch |e| ctx.die("show: {t}", .{e});
}

pub fn run(ctx: *Ctx, args: []const [:0]const u8, list: bool) void {
    var repo = ctx.openRepo();
    var c = Command{ .ctx = ctx, .store = .{ .repo = &repo }, .walker = .{ .repo = &repo }, .list = list, .format = if (list) .ids else .medium };
    c.execute(args) catch |e| ctx.die("revision walk: {t}", .{e});
}

pub const Command = struct {
    ctx: *Ctx,
    store: refs.Store,
    walker: log.Walker,
    list: bool,
    notes: @import("hist2_notes.zig").Display = .{},
    showing: bool = false,
    diff: display_mod.Diff = .{},
    date_set: bool = false,
    filter: @import("history_filter.zig").Filter = .{},
    show_parents: bool = false,
    opts: log.Options = .{},
    mailmap: @import("sign_mailmap.zig").Map = .{},
    use_map: bool = false,
    show_signature: bool = false,
    format: Format,
    template: Str = "",
    terminator: bool = true,
    count: bool = false,
    use_bitmap: bool = false,
    list_objects: bool = false,
    abbrev: bool = false,
    width: usize = 7,
    header: bool = false,
    no_header: bool = false,
    separator: u8 = '\n',
    latin1: bool = false,
    cfg: @import("config.zig").Config = .{},
    date: dates.Mode = .default,
    decorate: Decorate = .no,
    head: refs.Ref = undefined,
    labels: std.ArrayList(refs.Ref) = .empty,

    fn number(c: *Command, v: Str) usize {
        return std.fmt.parseInt(usize, v, 10) catch c.ctx.die("invalid number: {s}", .{v});
    }
    fn pretty(c: *Command, value: Str) void {
        var v = value;
        for (0..32) |_| {
            if (std.meta.stringToEnum(Format, v) != null or mem.indexOfScalar(u8, v, '%') != null or starts(v, "format:") or starts(v, "tformat:")) break;
            v = c.cfg.get("pretty", v) orelse break;
        }
        c.terminator = true;
        if (std.meta.stringToEnum(Format, v)) |f| {
            if (f == .custom or f == .ids) c.ctx.die("invalid --pretty format: {s}", .{v});
            c.format = f;
            return;
        }
        c.format = .custom;
        c.terminator = !starts(v, "format:") and v.len != 0;
        c.template = if (starts(v, "tformat:")) v[8..] else if (starts(v, "format:")) v[7..] else if (v.len == 0 or mem.indexOfScalar(u8, v, '%') != null) v else c.ctx.die("invalid --pretty format: {s}", .{v});
    }
    fn revision(c: *Command, set: *hist.Set, arg: Str) !void {
        const start = set.tips.items.len;
        set.parse(arg) catch {
            if (starts(arg, "^")) c.ctx.die("bad revision '{s}'", .{arg});
            c.ctx.die("ambiguous argument '{s}': unknown revision or path not in the working tree.\nUse '--' to separate paths from revisions, like this:\n'git <command> [<revision>...] -- [<file>...]'", .{arg});
        };
        // rev-parse prints the right endpoint first. The queue breaks ties left first.
        const added = set.tips.items[start..];
        if (added.len >= 2 and added[1].left) mem.swap(hist.Tip, &added[0], &added[1]);
    }
    fn execute(c: *Command, args: []const [:0]const u8) !void {
        const ctx = c.ctx;
        const r = c.store.repo;
        c.head = try c.store.follow("HEAD");
        c.cfg = try @import("cmd_config.zig").read(ctx, r);
        c.use_map = !c.list and refs.boolean(c.cfg.get("log", "mailmap"), true);
        c.show_signature = refs.boolean(c.cfg.get("log", "showSignature"), false);
        c.width = @import("pack_store.zig").autoWidth(r);
        c.latin1 = isLatin1(c.cfg.get("i18n", "logOutputEncoding") orelse c.cfg.get("i18n", "commitEncoding") orelse "");
        var explicit = false;
        var end_options = false;
        var unsorted = c.showing;
        c.opts.no_walk = c.showing;
        var ignore_missing = false;
        var set = hist.Set{ .store = &c.store, .err = ctx.err };
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const v = args[i];
            if (!end_options and (eq(v, "--mailmap") or eq(v, "--use-mailmap") or eq(v, "--no-mailmap") or eq(v, "--no-use-mailmap"))) {
                c.use_map = !starts(v, "--no-");
            } else if (!end_options and (eq(v, "--show-signature") or eq(v, "--no-show-signature"))) {
                c.show_signature = eq(v, "--show-signature");
            } else if (eq(v, "--")) {
                c.filter.paths = args[i + 1 ..];
                break;
            } else if (end_options) {
                explicit = true;
                try c.revision(&set, v);
            } else if (!c.list and try c.notes.option(ctx.gpa, v)) {
                continue;
            } else if (eq(v, "--end-of-options")) {
                end_options = true;
            } else if (eq(v, "--no-commit-header") and c.list) {
                c.no_header = true;
            } else if (eq(v, "--header") and c.list) {
                c.header = true;
                c.format = .raw;
            } else if (eq(v, "--no-color") or eq(v, "--color=auto") or eq(v, "--color=never")) {
                continue;
            } else if (eq(v, "-z")) {
                c.separator = 0;
            } else if (eq(v, "--no-walk") or starts(v, "--no-walk=")) {
                c.opts.no_walk = true;
                unsorted = eq(v, "--no-walk=unsorted");
            } else if (eq(v, "--ignore-missing")) {
                ignore_missing = true;
            } else if (eq(v, "--stdin")) {
                explicit = true;
                var it = mem.tokenizeScalar(u8, ctx.readStdin(), '\n');
                while (it.next()) |line| try c.revision(&set, line);
            } else if (eq(v, "--grep") or eq(v, "--author") or eq(v, "--committer") or eq(v, "--since") or eq(v, "--until") or eq(v, "--glob")) {
                i += 1;
                if (i >= args.len) ctx.die("{s} requires an argument", .{v});
                const opt = c.store.fmt("{s}={s}", .{ v, args[i] });
                if (eq(v, "--glob")) {
                    explicit = true;
                    try c.revision(&set, opt);
                } else _ = try c.filter.option(ctx.gpa, opt);
            } else if (starts(v, "--exclude=")) {
                try c.revision(&set, v);
            } else if (hist.Set.selector(v) or eq(v, "--not")) {
                if (!eq(v, "--not")) explicit = true;
                try c.revision(&set, v);
                if (eq(v, "--all") and eq(c.head.name, "HEAD") and c.head.value.oid != null) try c.revision(&set, "HEAD");
            } else if (!c.list and try c.diff.option(ctx.gpa, v)) {
                continue;
            } else if (try c.filter.option(ctx.gpa, v)) {
                continue;
            } else if (eq(v, "--parents")) {
                c.show_parents = true;
            } else if (eq(v, "--children")) {
                c.filter.children = true;
            } else if (eq(v, "--author-date-order")) {
                c.opts.order = .author;
            } else if (eq(v, "--reverse")) {
                c.opts.reverse = true;
            } else if (eq(v, "--count") and c.list) {
                c.count = true;
            } else if (eq(v, "--use-bitmap-index") and c.list) {
                c.use_bitmap = true;
            } else if (eq(v, "--objects") and c.list) {
                c.list_objects = true;
            } else if (eq(v, "--first-parent")) {
                c.opts.first_parent = true;
            } else if (eq(v, "--topo-order")) {
                c.opts.order = .topo;
            } else if (eq(v, "--date-order")) {
                c.opts.order = .date;
            } else if (starts(v, "--skip=")) {
                c.opts.skip = c.number(v[7..]);
            } else if (starts(v, "--max-count=")) {
                c.opts.limit = c.number(v[12..]);
            } else if (eq(v, "-n") or eq(v, "--max-count") or eq(v, "--skip")) {
                i += 1;
                if (i >= args.len) ctx.die("{s} requires an argument", .{v});
                if (eq(v, "--skip")) c.opts.skip = c.number(args[i]) else c.opts.limit = c.number(args[i]);
            } else if (v.len > 1 and v[0] == '-' and std.ascii.isDigit(v[1])) {
                c.opts.limit = c.number(v[1..]);
            } else if (starts(v, "-n")) {
                c.opts.limit = c.number(v[2..]);
            } else if (eq(v, "--oneline")) {
                c.format = .oneline;
                c.abbrev = true;
            } else if (eq(v, "--abbrev-commit")) {
                c.abbrev = true;
            } else if (eq(v, "--no-abbrev-commit")) {
                c.abbrev = false;
            } else if (starts(v, "--abbrev=")) {
                c.width = c.number(v[9..]);
            } else if (eq(v, "--no-abbrev")) {
                c.width = r.algo.hexLen();
            } else if (eq(v, "--decorate") or eq(v, "--decorate=short")) {
                c.decorate = .short;
            } else if (eq(v, "--decorate=full")) {
                c.decorate = .full;
            } else if (eq(v, "--no-decorate") or eq(v, "--decorate=no") or eq(v, "--decorate=auto")) {
                c.decorate = .no;
            } else if (eq(v, "--pretty")) {
                c.format = .medium;
            } else if (starts(v, "--pretty=") or starts(v, "--format=")) {
                c.pretty(v[9..]);
            } else if (starts(v, "--date=")) {
                const d = v[7..];
                c.date_set = true;
                c.date = if (eq(d, "format:%Y-%m-%d")) .short else if (eq(d, "iso8601")) .iso else if (eq(d, "iso8601-strict")) .@"iso-strict" else if (eq(d, "rfc2822")) .rfc else std.meta.stringToEnum(dates.Mode, d) orelse ctx.die("unknown date format {s}", .{d});
            } else if (starts(v, "-")) ctx.die("unrecognized argument: {s}", .{v}) else {
                explicit = true;
                try c.revision(&set, v);
            }
        }
        for (set.tips.items) |tip| if (tip.negative) {
            c.opts.no_walk = false;
            break;
        };
        if (c.opts.no_walk) c.opts.order = if (unsorted) .input else .normal;
        for (set.tips.items) |tip| {
            if (c.showing and c.opts.no_walk and !tip.negative and try display_mod.object(ctx, &c.store, tip, c.date)) continue;
            const oid = refs.peel(r, tip.id, .commit) catch |e| switch (e) {
                error.WrongType => continue,
                else => if (ignore_missing) continue else ctx.die("bad object {s}", .{tip.name}),
            };
            if (tip.negative) try c.walker.exclude(oid) else try c.walker.include(oid);
        }
        if (!explicit and !c.list and c.filter.ancestry and c.head.value.oid != null) try c.revision(&set, "HEAD");
        if (c.list and (c.use_bitmap or c.list_objects) and explicit and !c.filter.sides and c.filter.paths.len == 0 and c.opts.limit == std.math.maxInt(usize) and c.opts.skip == 0 and !c.opts.first_parent and !c.opts.no_walk) {
            var inc: std.ArrayList(Oid) = .empty;
            var exc: std.ArrayList(Oid) = .empty;
            var extra_tags: std.ArrayList(Oid) = .empty;
            for (set.tips.items) |tip| {
                const oid = refs.peel(r, tip.id, .commit) catch continue;
                if (tip.negative) {
                    try exc.append(ctx.gpa, oid);
                } else {
                    try inc.append(ctx.gpa, oid);
                    if (c.list_objects and !tip.id.eql(oid)) try extra_tags.append(ctx.gpa, tip.id);
                }
            }
            const bm = @import("pack_bitmap.zig");
            if (c.use_bitmap and c.count) {
                if (try bm.countQuery(ctx.gpa, r, inc.items, exc.items, extra_tags.items, c.list_objects)) |n| {
                    return ctx.out.print("{d}\n", .{n});
                }
            } else if (c.use_bitmap and c.list_objects) {
                if (try bm.listObjects(ctx.gpa, r, inc.items, exc.items, extra_tags.items, ctx.out)) return;
            }
            if (c.list_objects) {
                return bm.fallbackObjects(ctx.gpa, r, inc.items, exc.items, extra_tags.items, c.count, ctx.out);
            }
        }
        if (c.list and c.count and args.len == 2 and (eq(args[0], "--all") or eq(args[1], "--all")) and
            refs.boolean(c.cfg.get("core", "commitgraph"), true))
        {
            if (@import("perf_graph.zig").count(ctx, &c.walker)) |n| return ctx.out.print("{d}\n", .{n}) else |_| {}
        }
        if (c.use_map or c.format == .custom) c.mailmap = try @import("sign_mailmap.zig").Map.load(ctx, r, &c.cfg);
        if (c.use_map) c.filter.mailmap = c.mailmap;
        try c.filter.prepare(r, set.tips.items);
        c.opts.filter = &c.filter;
        if (!explicit) {
            if (c.list) ctx.usage("git rev-list [<options>] <commit>... [--] [<path>...]");
            const head = c.head.value.oid orelse ctx.die("your current branch '{s}' does not have any commits yet", .{strip(c.head.name)});
            try c.walker.include(head);
        }
        const decorations = c.decorate != .no or mem.indexOf(u8, c.template, "%d") != null or mem.indexOf(u8, c.template, "%D") != null;
        if (decorations) {
            for (try c.store.list()) |ref| {
                const raw = ref.value.oid orelse continue;
                const oid = refs.peel(r, raw, .commit) catch |e| switch (e) {
                    error.WrongType => continue,
                    else => return e,
                };

                if (decorations and (starts(ref.name, "refs/heads/") or starts(ref.name, "refs/tags/") or starts(ref.name, "refs/remotes/") or eq(ref.name, "refs/stash")))
                    try c.labels.append(ctx.gpa, .{ .name = ref.name, .value = .{ .oid = oid } });
            }
        }
        const records = try c.walker.walk(c.opts);
        if (c.count and c.filter.sides) {
            var left: usize = 0;
            for (records) |rec| {
                if (c.filter.left.contains(rec.oid)) left += 1;
            }
            return ctx.out.print("{d}\t{d}\n", .{ left, records.len - left });
        }
        if (c.count) return ctx.out.print("{d}\n", .{records.len});
        if (!c.list) try c.notes.prepare(ctx, &c.store, c.cfg, mem.indexOf(u8, c.template, "%N") != null);
        for (records, 0..) |record, j| {
            var display = record.*;
            // Keep the original bytes available to commit --amend.
            if (!c.latin1 and isLatin1(encoding(record))) {
                var converted: std.ArrayList(u8) = .empty;
                for (record.message) |b| {
                    if (b < 128) try converted.append(ctx.gpa, b) else try converted.appendSlice(ctx.gpa, &.{ 0xc0 | (b >> 6), 0x80 | (b & 63) });
                }
                display.message = converted.items;
            }
            const rec = &display;
            if (c.format == .custom) {
                if (!c.list and !c.terminator and j > 0) try ctx.out.writeByte(c.separator);
                if (c.list and !c.no_header) try ctx.out.print("commit {s}\n", .{try c.hex(rec.oid, c.abbrev)});
                if (c.show_signature) try c.signature(rec);
                const text = try c.expand(rec);
                try ctx.out.writeAll(text);
                if (if (c.list) text.len != 0 else c.terminator) try ctx.out.writeByte(c.separator);
            } else {
                const long = c.format != .ids and c.format != .oneline and c.format != .reference;
                if (!c.list and long and j > 0) try ctx.out.writeByte(c.separator);
                if (c.use_map) {
                    display.author = c.mailmap.apply(display.author);
                    display.committer = c.mailmap.apply(display.committer);
                }
                try c.builtin(rec);
                if (!c.list) try c.notes.write(&c.store, ctx.out, rec.oid, false, c.format == .oneline);
                if (c.list and long) try ctx.out.writeByte(if (c.header) 0 else '\n');
            }
            try c.diff.emit(ctx, rec, c.showing, c.filter.paths, c.separator == 0, c.format != .oneline and (c.format != .custom or c.template.len != 0));
        }
    }
    fn hex(c: *Command, oid: Oid, short: bool) !Str {
        const buf = try c.ctx.gpa.create([64]u8);
        return if (short) refs.abbrev(c.store.repo, oid, c.width, buf) else oid.hex(buf);
    }
    fn parents(c: *Command, out: *std.Io.Writer, rec: *const log.Record, short: bool) !void {
        for (rec.parents, 0..) |oid, j| {
            if (j != 0) try out.writeByte(' ');
            try out.writeAll(try c.hex(oid, short));
        }
    }
    fn label(c: *Command, name: Str) Str {
        return if (c.decorate == .full) name else strip(name);
    }
    fn labelsFor(c: *Command, out: *std.Io.Writer, oid: Oid, wrap: bool) !void {
        var sep: Str = if (wrap) " (" else "";
        const head = c.head.value.oid != null and oid.eql(c.head.value.oid.?);
        if (head) {
            try out.print("{s}HEAD", .{sep});
            if (starts(c.head.name, "refs/heads/")) try out.print(" -> {s}", .{c.label(c.head.name)});
            sep = ", ";
        }
        var it = mem.reverseIterator(c.labels.items);
        while (it.next()) |ref| {
            if (!oid.eql(ref.value.oid.?) or (head and eq(ref.name, c.head.name))) continue;
            try out.writeAll(sep);
            if (starts(ref.name, "refs/tags/")) try out.writeAll("tag: ");
            try out.writeAll(c.label(ref.name));
            sep = ", ";
        }
        if (wrap and eq(sep, ", ")) try out.writeByte(')');
    }
    fn signature(c: *Command, rec: *const log.Record) !void {
        const result = try @import("sign.zig").verify(c.ctx, c.store.repo, &c.cfg, rec.oid);
        try c.ctx.out.writeAll(result.text);
    }
    fn builtin(c: *Command, rec: *const log.Record) !void {
        const w = c.ctx.out;
        const f = c.format;
        const hash = try c.hex(rec.oid, c.abbrev);
        if (f == .email) return display_mod.email(c.ctx, rec, hash);
        if (f == .reference) return w.print("{s} ({s}, {s}){c}", .{ try c.hex(rec.oid, true), (try log.Message.parse(c.ctx.gpa, rec.message)).subject, try dates.format(c.ctx, rec.author.date, if (c.date_set) c.date else .short), c.separator });
        if (rec.boundary or c.filter.sides) {
            try w.writeByte(c.mark(rec));
            if (!c.list) try w.writeByte(' ');
        }
        if (f == .ids or f == .oneline) {
            try w.writeAll(hash);
            if (c.show_parents or c.filter.children) {
                for (if (c.filter.children) rec.links.items else rec.parents) |id| try w.print(" {s}", .{try c.hex(id, c.abbrev)});
            }
            if (f == .ids) return w.writeByte('\n');
        } else {
            if (f != .oneline and !c.header) try w.writeAll("commit ");
            try w.writeAll(hash);
        }
        if (c.decorate != .no) try c.labelsFor(w, rec.oid, true);
        const msg = try log.Message.parse(c.ctx.gpa, rec.message);
        if (f == .oneline) {
            try w.writeByte(' ');
            if (c.show_signature) try c.signature(rec);
            return w.print("{s}{c}", .{ msg.subject, c.separator });
        }
        try w.writeByte('\n');
        if (c.show_signature) try c.signature(rec);
        if (f == .raw) try w.print("{s}\n", .{rec.headers}) else {
            if (rec.parents.len > 1) {
                try w.writeAll("Merge: ");
                try c.parents(w, rec, true);
                try w.writeByte('\n');
            }
            try w.print("Author: {s}{s} <{s}>\n", .{ if (f == .fuller) @as(Str, "    ") else "", rec.author.name, rec.author.email });
            if (f == .medium or f == .fuller) try w.print("{s}{s}\n", .{ if (f == .fuller) @as(Str, "AuthorDate: ") else "Date:   ", try dates.format(c.ctx, rec.author.date, c.date) });
            if (f == .full or f == .fuller) try w.print("Commit: {s}{s} <{s}>\n", .{ if (f == .fuller) @as(Str, "    ") else "", rec.committer.name, rec.committer.email });
            if (f == .fuller) try w.print("CommitDate: {s}\n", .{try dates.format(c.ctx, rec.committer.date, c.date)});
        }
        const text = if (f == .short) msg.title else mem.trimEnd(u8, rec.message, "\n");
        if (text.len != 0) {
            try w.writeByte('\n');
            var lines = mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| try w.print("    {s}\n", .{line});
        }
    }
    fn mark(c: *Command, rec: *const log.Record) u8 {
        return if (rec.boundary) '-' else if (c.filter.left.contains(rec.oid)) '<' else '>';
    }
    pub fn expand(c: *Command, rec: *const log.Record) !Str {
        var out: std.Io.Writer.Allocating = .init(c.ctx.gpa);
        const w = &out.writer;
        const msg = try log.Message.parse(c.ctx.gpa, rec.message);
        var signature_result: ?@import("sign.zig").Result = null;
        const t = c.template;
        const Pad = @import("history_pretty.zig").Pad;
        var pad: ?Pad = null;
        var i: usize = 0;
        while (i < t.len) : (i += 1) {
            if (t[i] != '%' or i + 1 == t.len) {
                try w.writeByte(t[i]);
                continue;
            }
            i += 1;
            if (t[i] == '<' or t[i] == '>') {
                if (mem.indexOfScalarPos(u8, t, i, ')')) |end| if (Pad.parse(t[i..end])) |spec| {
                    pad = spec;
                    i = end;
                    continue;
                };
            }
            const magic = if (i + 1 < t.len and mem.indexOfScalar(u8, "+- ", t[i]) != null) t[i] else 0;
            if (magic != 0) i += 1;
            const at = w.end;
            const ch = t[i];
            switch (ch) {
                '%' => try w.writeByte('%'),
                'n' => try w.writeByte('\n'),
                'H', 'h' => try w.writeAll(try c.hex(rec.oid, ch == 'h')),
                'T', 't' => try w.writeAll(try c.hex(rec.tree, ch == 't')),
                'P', 'p' => try c.parents(w, rec, ch == 'p'),
                'C' => {
                    const rest = t[i + 1 ..];
                    if (starts(rest, "(")) {
                        if (mem.indexOfScalar(u8, rest, ')')) |end| {
                            i += end + 1;
                            continue;
                        }
                    }
                    for ([_]Str{ "red", "green", "blue", "reset" }) |color| {
                        if (starts(rest, color)) {
                            i += color.len;
                            break;
                        }
                    } else try w.writeAll("%C");
                },
                'N' => if (c.list) try w.writeAll(try display_mod.notes(&c.store, rec.oid)) else if (c.notes.enabled == false) try w.writeAll("%N") else try c.notes.write(&c.store, w, rec.oid, true, false),
                'm' => try w.writeByte(c.mark(rec)),
                's' => try w.writeAll(msg.subject),
                'b' => try w.writeAll(msg.body),
                'e' => try w.writeAll(encoding(rec)),
                'B' => try w.writeAll(rec.message),
                'd', 'D' => try c.labelsFor(w, rec.oid, ch == 'd'),
                'x' => {
                    if (i + 2 < t.len) if (std.fmt.parseInt(u8, t[i + 1 .. i + 3], 16)) |b| {
                        try w.writeByte(b);
                        i += 2;
                        continue;
                    } else |_| {};
                    try w.writeAll("%x");
                },
                'G' => {
                    if (i + 1 < t.len and mem.indexOfScalar(u8, "?SKFPTG", t[i + 1]) != null) {
                        if (signature_result == null) signature_result = try @import("sign.zig").verify(c.ctx, c.store.repo, &c.cfg, rec.oid);
                        i += 1;
                        try w.writeAll(signature_result.?.field(t[i]));
                    } else try w.writeAll("%G");
                },
                'a', 'c' => {
                    const who = if (ch == 'a') rec.author else rec.committer;
                    const code = if (i + 1 < t.len) t[i + 1] else 0;
                    const mode: ?dates.Mode = switch (code) {
                        'd' => c.date,
                        'D' => .rfc,
                        'r' => .relative,
                        'i' => .iso,
                        'I' => .@"iso-strict",
                        's' => .short,
                        't' => .unix,
                        else => null,
                    };
                    if (mode) |m| {
                        try w.writeAll(try dates.format(c.ctx, who.date, m));
                    } else if (code == 'N' or code == 'E' or code == 'L') {
                        const mapped = c.mailmap.apply(who);
                        try w.writeAll(if (code == 'N') mapped.name else if (code == 'E') mapped.email else mem.sliceTo(mapped.email, '@'));
                    } else if (code == 'n') {
                        try w.writeAll(who.name);
                    } else if (code == 'e') {
                        try w.writeAll(who.email);
                    } else if (code == 'l') {
                        try w.writeAll(who.email[0 .. mem.indexOfScalar(u8, who.email, '@') orelse who.email.len]);
                    } else {
                        try w.print("%{c}", .{ch});
                        continue;
                    }
                    i += 1;
                },
                else => try w.print("%{c}", .{ch}),
            }
            if (pad) |spec| {
                try spec.apply(w, at);
                pad = null;
            }
            if (w.end == at) {
                if (magic == '-') while (w.end != 0 and w.buffer[w.end - 1] == '\n') {
                    w.end -= 1;
                };
            } else if (magic == '+' or magic == ' ') {
                try w.writeByte(0);
                mem.copyBackwards(u8, w.buffer[at + 1 .. w.end], w.buffer[at .. w.end - 1]);
                w.buffer[at] = if (magic == '+') '\n' else ' ';
            }
        }
        return out.written();
    }
};

fn encoding(rec: *const log.Record) Str {
    var lines = mem.splitScalar(u8, rec.headers, '\n');
    while (lines.next()) |line| if (starts(line, "encoding ")) return line[9..];
    return "";
}

fn isLatin1(name: Str) bool {
    return std.ascii.eqlIgnoreCase(name, "ISO8859-1") or std.ascii.eqlIgnoreCase(name, "ISO-8859-1");
}
