//! Diffstat layout uses a shared name column and a shared scale for all
//! visible bars. A count limit affects layout but not the totals.
const std = @import("std");
const output = @import("diff_output.zig");
const diff = @import("diff.zig");
const quoted = @import("cmd_index.zig").quoted;
const Output = output.Output;
const Change = output.Change;
const Bytes = []const u8;
const Writer = std.Io.Writer;
pub const Options = struct {
    width: usize = 80,
    names: usize = 0,
    graph: usize = 0,
    count: usize = 0,
    compact: bool = false,
};

fn digits(n: usize) usize {
    return if (n == 0) 1 else std.math.log10_int(n) + 1;
}

fn limited(n: usize, max: usize) usize {
    return if (max == 0) n else @min(n, max);
}

fn pairName(o: Output, x: Bytes, y: Bytes) !Bytes {
    const left = try o.label("", x);
    const right = try o.label("", y);
    if (left[0] == '"' or right[0] == '"') return std.fmt.allocPrint(o.a, "{s} => {s}", .{ left, right });
    var start: usize = 0;
    for (0..@min(x.len, y.len)) |i| {
        if (x[i] != y[i]) break;
        if (x[i] == '/') start = i + 1;
    }
    var tail: usize = 0;
    // A shared slash can delimit both parts when only one path
    // has a middle component, e.g. d/{ => f}/e.
    for (1..@min(x.len, y.len) - (start -| 1) + 1) |i| {
        if (x[x.len - i] != y[y.len - i]) break;
        if (x[x.len - i] == '/') tail = i;
    }
    if (start + tail == 0) return std.fmt.allocPrint(o.a, "{s} => {s}", .{ left, right });
    return std.fmt.allocPrint(o.a, "{s}{{{s} => {s}}}{s}", .{ x[0..start], x[start..@max(start, x.len - tail)], y[start..@max(start, y.len - tail)], x[x.len - tail ..] });
}

fn note(c: Change) Bytes {
    if (std.mem.eql(u8, c.old.path, c.new.path)) {
        if (c.old.mode == 0) return switch (c.new.mode) {
            0o100755 => " (new +x)",
            0o120000 => " (new +l)",
            else => " (new)",
        };
        if (c.new.mode == 0) return " (gone)";
    }
    if (c.old.mode == c.new.mode) return "";
    if (c.new.mode == 0o120000) return " (mode +l)";
    if (c.old.mode == 0o120000) return " (mode -l)";
    if (c.old.mode == 0 or c.new.mode == 0) return "";
    if ((c.old.mode ^ c.new.mode) & 0o100 != 0) return if (c.old.mode & 0o100 == 0) " (mode +x)" else " (mode -x)";
    return "";
}

const Row = struct {
    name: Bytes,
    added: usize,
    removed: usize,
    binary: bool,

    fn make(o: Output, c: *Change) !Row {
        const w = o.w;
        const pair = !std.mem.eql(u8, c.old.path, c.new.path);
        const name = if (pair) try pairName(o, c.old.path, c.new.path) else try o.label("", c.path());
        const old = try c.old.load(o.repo);
        const new = try c.new.load(o.repo);
        var row = Row{ .name = name, .added = 0, .removed = 0, .binary = !o.text and (diff.binary(old) or diff.binary(new)) };
        if (!c.old.oid.eql(c.new.oid)) {
            if (row.binary) {
                row.added = new.len;
                row.removed = old.len;
            } else {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const script = try diff.compare(arena.allocator(), old, new, o.lines);
                row.added = script.added;
                row.removed = script.deleted;
            }
        }
        if (o.fmt.num) {
            if (row.binary) try w.writeAll("-\t-\t") else try w.print("{d}\t{d}\t", .{ row.added, row.removed });
            if (o.zero and pair) {
                try w.print("\x00{s}\x00{s}", .{ c.old.path, c.new.path });
            } else try w.writeAll(if (o.zero) c.path() else name);
            try w.writeByte(o.term());
        }
        if (o.stat.compact) row.name = try std.mem.concat(o.a, u8, &.{ name, note(c.*) });
        return row;
    }
};

const Layout = struct {
    name: usize = 0,
    graph: usize = 0,
    number: usize = 1,
    peak: usize = 0,

    fn measure(rows: []const Row, opt: Options) Layout {
        var l: Layout = .{};
        for (rows) |row| {
            l.name = @max(l.name, row.name.len);
            if (row.binary) {
                l.number = 3;
                l.graph = @max(l.graph, 10 + digits(row.added) + digits(row.removed));
            } else l.peak = @max(l.peak, row.added + row.removed);
        }
        l.number = @max(l.number, digits(l.peak));
        l.graph = limited(@max(l.graph, l.peak), opt.graph);
        l.name = limited(l.name, opt.names);
        // Account for padding, separator, change count and final newline.
        const fixed = 6 + l.number;
        const width = @max(opt.width, 16 + fixed);
        const available = width - fixed;
        if (l.name + l.graph > available) {
            const share = @max(6, width * 3 / 8 -| fixed);
            l.graph = @min(l.graph, share);
            l.name = @min(l.name, available - l.graph);
            l.graph = available - l.name;
        }
        return l;
    }

    fn scale(l: Layout, n: usize) usize {
        if (n == 0 or l.graph > l.peak) return n;
        return 1 + n * (l.graph - 1) / l.peak;
    }

    fn print(l: Layout, w: *Writer, row: Row) !void {
        try w.writeByte(' ');
        var name = row.name;
        var space = l.name;
        if (name.len > space) {
            try w.writeAll("...");
            space -|= 3;
            name = name[name.len - space ..];
            if (std.mem.indexOfScalar(u8, name, '/')) |slash| name = name[slash..];
        }
        try w.writeAll(name);
        try w.splatByteAll(' ', space - name.len);
        try w.writeAll(" | ");
        if (row.binary) {
            try w.splatByteAll(' ', l.number - 3);
            try w.writeAll("Bin");
            if (row.added + row.removed != 0) try w.print(" {d} -> {d} bytes", .{ row.removed, row.added });
        } else {
            const n = row.added + row.removed;
            try w.splatByteAll(' ', l.number - digits(n));
            try w.print("{d}", .{n});
            if (n != 0) {
                try w.writeByte(' ');
                const bars = @max(l.scale(n), @as(usize, if (row.added != 0 and row.removed != 0) 2 else 1));
                const plus = if (row.added < row.removed) l.scale(row.added) else bars - l.scale(row.removed);
                try w.splatByteAll('+', plus);
                try w.splatByteAll('-', bars - plus);
            }
        }
        try w.writeByte('\n');
    }
};

fn totals(w: *Writer, files: usize, added: usize, removed: usize) !void {
    try w.print(" {d} file{s} changed", .{ files, if (files == 1) "" else "s" });
    if (added != 0 or removed == 0) try w.print(", {d} insertion{s}(+)", .{ added, if (added == 1) "" else "s" });
    if (removed != 0 or added == 0) try w.print(", {d} deletion{s}(-)", .{ removed, if (removed == 1) "" else "s" });
    try w.writeByte('\n');
}

pub fn show(o: Output, changes: []Change) !bool {
    var rows: std.ArrayList(Row) = .empty;
    var added: usize = 0;
    var removed: usize = 0;
    for (changes) |*c| {
        if (c.same() or c.old.mode == 0o40000 or c.new.mode == 0o40000) continue;
        const row = try Row.make(o, c);
        if (!row.binary) {
            added += row.added;
            removed += row.removed;
        }
        try rows.append(o.a, row);
    }
    if (rows.items.len == 0) return false;
    if (o.fmt.stat) {
        const visible = rows.items[0..limited(rows.items.len, o.stat.count)];
        const layout = Layout.measure(visible, o.stat);
        for (visible) |row| try layout.print(o.w, row);
        if (visible.len < rows.items.len) try o.w.writeAll(" ...\n");
        try totals(o.w, rows.items.len, added, removed);
    }
    if (o.fmt.short) try totals(o.w, rows.items.len, added, removed);
    return true;
}

pub fn summary(o: Output, changes: []Change) !bool {
    var emitted = false;
    for (changes) |c| {
        const x = c.old.mode;
        const y = c.new.mode;
        if (c.move != .none) {
            try o.w.print(" {t} {s} ({d}%)\n", .{ c.move, try pairName(o, c.old.path, c.new.path), c.score });
            if (x != y) try o.w.print(" mode change {o:0>6} => {o:0>6}\n", .{ x, y });
            emitted = true;
            continue;
        }
        if (x == y) continue;
        if (x == 0) {
            try o.w.print(" create mode {o:0>6} ", .{y});
        } else if (y == 0) {
            try o.w.print(" delete mode {o:0>6} ", .{x});
        } else try o.w.print(" mode change {o:0>6} => {o:0>6} ", .{ x, y });
        try quoted(o.w, if (y == 0) c.old.path else c.new.path, o.high);
        try o.w.writeByte('\n');
        emitted = true;
    }
    return emitted;
}
