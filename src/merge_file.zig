//! Merge the two base-relative edit scripts. Each region carries offsets
//! into all three inputs so a refined conflict can retain its original base.
const std = @import("std");
const diff = @import("diff.zig");
const refs = @import("refs.zig");
const repository = @import("repo.zig");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const Lines = []const Str;
const Alloc = std.mem.Allocator;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
pub const Style = enum { merge, diff3, zdiff3 };
pub const Options = struct {
    style: Style = .merge,
    favor: enum { normal, ours, theirs, both } = .normal,
    size: usize = 7,
    labels: [3]Str,
    algorithm: diff.Options = .{ .indent = false },
};
pub const Result = struct { data: Str, conflicts: usize };
const Region = struct {
    left: Lines,
    base: Lines,
    right: Lines,
    kind: enum { clean, conflict },
};
const Parts = std.ArrayList(Region);
fn joined(a: Alloc, l: Lines) !Str {
    return std.mem.join(a, "", l);
}
fn clean(a: Alloc, p: *Parts, l: Lines) !void {
    if (l.len != 0) try p.append(a, .{ .left = l, .right = &.{}, .base = &.{}, .kind = .clean });
}
fn conflict(a: Alloc, p: *Parts, l: Lines, b: Lines, r: Lines) !void {
    try p.append(a, .{ .left = l, .right = r, .base = b, .kind = .conflict });
}
fn refine(a: Alloc, p: *Parts, left: Lines, base: Lines, right: Lines, o: Options) !void {
    if (o.style == .merge) {
        const script = try diff.compare(a, try joined(a, left), try joined(a, right), o.algorithm);
        var i: usize = 0;
        for (script.edits) |e| {
            try clean(a, p, left[i..e.start[0]]);
            try conflict(a, p, left[e.start[0]..e.end[0]], base, right[e.start[1]..e.end[1]]);
            i = e.end[0];
        }
        return clean(a, p, left[i..]);
    }
    var start: usize = 0;
    var end: usize = 0;
    const n = @min(left.len, right.len);
    if (o.style == .zdiff3) {
        while (start < n and eq(left[start], right[start])) start += 1;
        while (start + end < n and eq(left[left.len - end - 1], right[right.len - end - 1])) end += 1;
    }
    try clean(a, p, left[0..start]);
    try conflict(a, p, left[start .. left.len - end], base, right[start .. right.len - end]);
    try clean(a, p, left[left.len - end ..]);
}
fn marker(w: *std.Io.Writer, c: u8, name: ?Str, size: usize, eol: Str) !void {
    try w.splatByteAll(c, size);
    if (name) |label| try w.print(" {s}", .{label});
    try w.writeAll(eol);
}
fn lines(w: *std.Io.Writer, l: Lines, eol: Str) !void {
    for (l) |line| try w.writeAll(line);
    if (l.len > 0 and !std.mem.endsWith(u8, l[l.len - 1], "\n")) try w.writeAll(eol);
}
fn small(gap: Lines) bool {
    if (gap.len <= 3) return true;
    for (gap) |line| for (line) |ch| {
        if (std.ascii.isAlphanumeric(ch)) return false;
    };
    return true;
}
fn render(a: Alloc, parts: []const Region, o: Options, eol: Str) !Result {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    var conflicts: usize = 0;
    var i: usize = 0;
    while (i < parts.len) : (i += 1) {
        const h = parts[i];
        if (h.kind == .clean) {
            try lines(w, h.left, "");
            continue;
        }
        var end = i;
        if (o.style == .merge) {
            while (end + 2 < parts.len and parts[end + 1].kind == .clean and small(parts[end + 1].left) and parts[end + 2].kind == .conflict) end += 2;
        }
        if (o.favor == .normal) {
            conflicts += 1;
            try marker(w, '<', o.labels[0], o.size, eol);
        }
        if (o.favor != .theirs) for (parts[i .. end + 1]) |piece| try lines(w, piece.left, if (o.favor == .ours) "" else eol);
        if (o.favor == .normal) {
            if (o.style != .merge) {
                try marker(w, '|', o.labels[1], o.size, eol);
                try lines(w, h.base, eol);
            }
            try marker(w, '=', null, o.size, eol);
        }
        if (o.favor != .ours) for (parts[i .. end + 1]) |piece| try lines(w, if (piece.kind == .clean) piece.left else piece.right, if (o.favor == .normal) eol else "");
        if (o.favor == .normal) try marker(w, '>', o.labels[2], o.size, eol);
        i = end;
    }
    return .{ .data = out.written(), .conflicts = conflicts };
}
pub fn merge(a: Alloc, ours: Str, base: Str, theirs: Str, o: Options) !Result {
    const l = try diff.compare(a, base, ours, o.algorithm);
    const r = try diff.compare(a, base, theirs, o.algorithm);
    const inputs = [2]Lines{ l.lines[1], r.lines[1] };
    var edits = [2][]const diff.Edit{ l.edits, r.edits };
    var pos = [2]usize{ 0, 0 };
    var at: usize = 0;
    var parts: Parts = .empty;
    while (edits[0].len + edits[1].len > 0) {
        var start: usize = std.math.maxInt(usize);
        for (edits) |list| if (list.len > 0) {
            start = @min(start, list[0].start[0]);
        };
        try clean(a, &parts, l.lines[0][at..start]);
        for (&pos) |*v| v.* += start - at;
        var end = start;
        var changed = [2]bool{ false, false };
        var after = pos;
        // Edits sharing a boundary also overlap, including insertions.
        while (true) {
            var again = false;
            for (&edits, 0..) |*list, k| {
                while (list.len > 0 and list.*[0].start[0] <= end) {
                    const e = list.*[0];
                    list.* = list.*[1..];
                    if (e.end[0] > end) {
                        for (&after) |*v| v.* += e.end[0] - end;
                        end = e.end[0];
                    }
                    after[k] = e.end[1] + (end - e.end[0]);
                    changed[k] = true;
                    again = true;
                }
            }
            if (!again) break;
        }
        const x = inputs[0][pos[0]..after[0]];
        const y = inputs[1][pos[1]..after[1]];
        if (!changed[0]) try clean(a, &parts, y) else if (!changed[1] or std.mem.eql(u8, try joined(a, x), try joined(a, y))) try clean(a, &parts, x) else try refine(a, &parts, x, l.lines[0][start..end], y, o);
        at = end;
        pos = after;
    }
    try clean(a, &parts, l.lines[0][at..]);
    var crlf = false;
    for ([_]Str{ ours, theirs, base }) |data| {
        const n = std.mem.indexOfScalar(u8, data, '\n') orelse continue;
        crlf = n > 0 and data[n - 1] == '\r';
        if (!crlf) break;
    }
    return render(a, parts.items, o, if (crlf) "\r\n" else "\n");
}
pub fn style(value: ?Str) Style {
    return std.meta.stringToEnum(Style, value orelse "") orelse .merge;
}

pub fn run(ctx: *Ctx, args: []const [:0]const u8) !void {
    const a = ctx.gpa;
    const usage = "git merge-file [<options>] <current> <base> <other>";
    var failure: repository.OpenFailure = .{};
    const repo: ?repository.Repo = repository.open(ctx.io, a, ctx.env, &failure) catch null;
    var o = Options{ .labels = undefined };
    if (repo) |*r| o.style = style((try refs.readConfig(r)).get("merge", "conflictstyle"));
    var print = false;
    var quiet = false;
    var objects = false;
    var labels: usize = 0;
    var paths: [3]Str = undefined;
    var n: usize = 0;
    var i: usize = 0;
    var options = true;
    while (i < args.len) : (i += 1) {
        const s = args[i];
        if (!options or s.len == 0 or s[0] != '-') {
            if (n == 3) ctx.usage(usage);
            paths[n] = s;
            n += 1;
        } else if (eq(s, "--")) {
            options = false;
        } else if (eq(s, "--object-id")) {
            objects = true;
        } else if (eq(s, "--stdout") or eq(s, "-p")) {
            print = true;
        } else if (eq(s, "-q") or eq(s, "--quiet")) {
            quiet = true;
        } else if (eq(s, "--ours")) {
            o.favor = .ours;
        } else if (eq(s, "--theirs")) {
            o.favor = .theirs;
        } else if (eq(s, "--union")) {
            o.favor = .both;
        } else if (eq(s, "--diff3")) {
            o.style = .diff3;
        } else if (eq(s, "--zdiff3")) {
            o.style = .zdiff3;
        } else if (eq(s, "--no-diff3")) {
            o.style = .merge;
        } else if (std.mem.startsWith(u8, s, "-L") or eq(s, "--marker-size") or std.mem.startsWith(u8, s, "--marker-size=")) {
            const label = s[1] == 'L';
            const len: usize = if (label) 2 else 13;
            var v: Str = undefined;
            if (s.len > len) v = s[if (label) len else len + 1..] else {
                i += 1;
                if (i >= args.len) ctx.usage(usage);
                v = args[i];
            }
            if (label) {
                if (labels >= 3) ctx.usage(usage);
                o.labels[labels] = v;
                labels += 1;
            } else {
                o.size = std.fmt.parseInt(u31, v, 10) catch ctx.usage(usage);
                if (o.size == 0) o.size = 7;
            }
        } else ctx.usage(usage);
    }
    if (n != 3) ctx.usage(usage);
    if (objects and repo == null) _ = ctx.openRepo();
    var data: [3]Str = undefined;
    for (paths, 0..) |path, k| {
        if (k >= labels) o.labels[k] = path;
        data[k] = if (objects) blk: {
            var other: ?u2 = null;
            const id = try @import("cmd_refs.zig").indexRevision(ctx, &repo.?, path, &other) orelse try refs.resolve(&repo.?, path, null);
            if (id.eql(@import("object.zig").hash(repo.?.algo, .blob, ""))) break :blk "";
            const obj = try repo.?.readObject(&id);
            if (obj.kind != .blob) return error.NotBlob;
            break :blk obj.data;
        } else std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, .unlimited) catch |e| {
            if (!quiet) try ctx.err.print("error: Could not stat {s}: {s}\n", .{ path, if (e == error.FileNotFound) "No such file or directory" else @errorName(e) });
            ctx.exit(255);
        };
        if (diff.binary(data[k])) {
            if (!quiet) try ctx.err.print("error: Cannot merge binary files: {s}\n", .{path});
            ctx.exit(255);
        }
    }
    const result = try merge(a, data[0], data[1], data[2], o);
    if (print) try ctx.out.writeAll(result.data) else if (objects) {
        const id = try repo.?.writeObject(.blob, result.data);
        var buf: [64]u8 = undefined;
        try ctx.out.print("{s}\n", .{id.hex(&buf)});
    } else {
        var lock = try @import("index.zig").Lock.acquire(ctx.io, try std.mem.concat(a, u8, &.{ paths[0], ".lock" }), paths[0]);
        defer lock.deinit(ctx.io);
        try lock.file.setPermissions(ctx.io, (try std.Io.Dir.cwd().statFile(ctx.io, paths[0], .{})).permissions);
        try lock.commit(ctx.io, result.data);
    }
    ctx.exit(@intCast(@min(127, result.conflicts)));
}
