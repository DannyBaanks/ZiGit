//! `git rev-parse --parseopt`: parse a command line against an option spec read
//! from stdin and print `set -- ...` for the shell to eval (or the usage text).
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const Args = []const [:0]const u8;

const Opt = struct {
    short: u8 = 0,
    long: Str = "",
    hint: Str = "",
    help: Str = "",
    arg: bool = false,
    optional: bool = false,
    hidden: bool = false,
    noneg: bool = false,
    heading: ?Str = null, // set for group headers
};

const flags = "*=?!";

fn parseSpec(a: std.mem.Allocator, text: Str, usage: *std.ArrayList(Str), opts: *std.ArrayList(Opt)) !void {
    var seen_dash = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!seen_dash) {
            if (std.mem.eql(u8, line, "--")) seen_dash = true else try usage.append(a, line);
            continue;
        }
        if (line.len == 0) continue;
        if (line[0] == ' ' or line[0] == '\t') {
            try opts.append(a, .{ .heading = std.mem.trim(u8, line, " \t") });
            continue;
        }
        const word_end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
        var word = line[0..word_end];
        const help = std.mem.trim(u8, line[word_end..], " \t");
        var o: Opt = .{ .help = help };
        // The spec word is `short,long` followed by flags and an optional hint.
        const fi = std.mem.indexOfAny(u8, word, flags);
        if (fi) |i| {
            var j = i;
            while (j < word.len and std.mem.indexOfScalar(u8, flags, word[j]) != null) : (j += 1) switch (word[j]) {
                '*' => o.hidden = true,
                '=' => o.arg = true,
                '?' => {
                    o.arg = true;
                    o.optional = true;
                },
                '!' => o.noneg = true,
                else => {},
            };
            o.hint = word[j..];
            word = word[0..i];
        }
        if (std.mem.indexOfScalar(u8, word, ',')) |c| {
            if (c == 1) o.short = word[0];
            o.long = word[c + 1 ..];
            if (c != 1 and c != 0) {
                try opts.append(a, .{ .heading = line });
                continue;
            }
        } else if (word.len == 1) {
            o.short = word[0];
        } else o.long = word;
        if (o.short == 0 and o.long.len == 0) {
            try opts.append(a, .{ .heading = line });
            continue;
        }
        try opts.append(a, o);
    }
}

fn usageText(a: std.mem.Allocator, usage: []const Str, opts: []const Opt, w: *std.Io.Writer) !void {
    _ = a;
    for (usage, 0..) |u, i| {
        if (i == 0) try w.print("usage: {s}\n", .{u}) else if (u.len == 0) try w.writeAll("\n") else try w.print("   or: {s}\n", .{u});
    }
    try w.writeAll("\n");
    for (opts) |o| {
        if (o.heading) |h| {
            try w.print("\n{s}\n", .{h});
            continue;
        }
        if (o.hidden) continue;
        var pos: usize = 4;
        try w.writeAll("    ");
        if (o.short != 0) {
            try w.print("-{c}", .{o.short});
            pos += 2;
            if (o.long.len != 0) {
                try w.writeAll(", ");
                pos += 2;
            }
        }
        if (o.long.len != 0) {
            const neg = if (o.noneg) "" else "[no-]";
            try w.print("--{s}{s}", .{ neg, o.long });
            pos += 2 + neg.len + o.long.len;
        }
        if (o.arg) {
            const hint = if (o.hint.len != 0) try std.fmt.allocPrint(std.heap.page_allocator, "<{s}>", .{o.hint}) else "...";
            const text = if (o.optional)
                (if (o.long.len != 0) try std.fmt.allocPrint(std.heap.page_allocator, "[={s}]", .{hint}) else try std.fmt.allocPrint(std.heap.page_allocator, "[{s}]", .{hint}))
            else
                try std.fmt.allocPrint(std.heap.page_allocator, " {s}", .{hint});
            try w.writeAll(text);
            pos += text.len;
        }
        if (pos <= 24) {
            try w.splatByteAll(' ', 24 - pos + 2);
        } else {
            try w.writeAll("\n");
            try w.splatByteAll(' ', 26);
        }
        try w.print("{s}\n", .{o.help});
    }
    try w.writeAll("\n");
}

fn quote(w: *std.Io.Writer, s: Str) !void {
    try w.writeByte('\'');
    for (s) |ch| {
        if (ch == '\'') try w.writeAll("'\\''") else try w.writeByte(ch);
    }
    try w.writeByte('\'');
}

pub fn run(c: *Ctx, args: Args) !void {
    const a = c.gpa;
    var keep_dashdash = false;
    var stuck_long = false;
    var stop_at_non = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: Str = args[i];
        if (std.mem.eql(u8, arg, "--keep-dashdash")) keep_dashdash = true else if (std.mem.eql(u8, arg, "--stuck-long")) stuck_long = true else if (std.mem.eql(u8, arg, "--stop-at-non-option")) stop_at_non = true else if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        } else break;
    }
    const argv = args[i..];

    var spec: std.Io.Writer.Allocating = .init(a);
    var in_buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(c.io, &in_buf);
    _ = stdin.interface.streamRemaining(&spec.writer) catch {};
    var usage: std.ArrayList(Str) = .empty;
    var opts: std.ArrayList(Opt) = .empty;
    try parseSpec(a, std.mem.trimEnd(u8, spec.written(), "\n"), &usage, &opts);
    if (usage.items.len == 0) c.die("no usage string given before the `--' separator", .{});

    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    var rest: std.ArrayList(Str) = .empty;
    try w.writeAll("set --");

    var idx: usize = 0;
    var done = false;
    while (idx < argv.len) : (idx += 1) {
        const arg: Str = argv[idx];
        if (done or arg.len < 2 or arg[0] != '-') {
            if (stop_at_non and !done and !(arg.len >= 2 and arg[0] == '-')) done = true;
            if (!done and !(arg.len >= 2 and arg[0] == '-')) {
                try rest.append(a, arg);
                continue;
            }
            try rest.append(a, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            if (keep_dashdash) try rest.append(a, arg);
            done = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return helpAndExit(c, a, usage.items, opts.items, true);
        if (arg[1] == '-') {
            var name = arg[2..];
            var value: ?Str = null;
            if (std.mem.indexOfScalar(u8, name, '=')) |e| {
                value = name[e + 1 ..];
                name = name[0..e];
            }
            var negated = false;
            var found: ?Opt = null;
            var n_match: usize = 0;
            var lookup = name;
            if (std.mem.startsWith(u8, name, "no-")) lookup = name[3..];
            for ([_]bool{ false, true }) |try_neg| {
                const nm = if (try_neg) lookup else name;
                if (try_neg and !std.mem.startsWith(u8, name, "no-")) break;
                for (opts.items) |o| {
                    if (o.heading != null or o.long.len == 0) continue;
                    if (std.mem.eql(u8, o.long, nm)) {
                        found = o;
                        n_match = 1;
                        negated = try_neg;
                        break;
                    }
                }
                if (found != null) break;
                n_match = 0;
                for (opts.items) |o| {
                    if (o.heading != null or o.long.len == 0) continue;
                    if (std.mem.startsWith(u8, o.long, nm) and nm.len > 0) {
                        found = o;
                        n_match += 1;
                        negated = try_neg;
                    }
                }
                if (n_match == 1) break;
                if (n_match > 1) break;
                found = null;
            }
            if (found == null or n_match > 1) {
                if (n_match > 1) try c.err.print("error: ambiguous option: {s}\n", .{name}) else try c.err.print("error: unknown option `{s}'\n", .{name});
                return helpAndExit(c, a, usage.items, opts.items, false);
            }
            const o = found.?;
            if (negated and !o.noneg) {
                try w.print(" --no-{s}", .{o.long});
                continue;
            }
            try emit(c, a, w, o, value, argv, &idx, stuck_long, usage.items, opts.items, true);
            continue;
        }
        // short option cluster
        var p: usize = 1;
        while (p < arg.len) : (p += 1) {
            const ch = arg[p];
            var found: ?Opt = null;
            for (opts.items) |o| if (o.heading == null and o.short == ch) {
                found = o;
            };
            if (found == null) {
                try c.err.print("error: unknown switch `{c}'\n", .{ch});
                return helpAndExit(c, a, usage.items, opts.items, false);
            }
            const o = found.?;
            if (o.arg) {
                const value: ?Str = if (p + 1 < arg.len) arg[p + 1 ..] else null;
                try emit(c, a, w, o, value, argv, &idx, stuck_long, usage.items, opts.items, false);
                break;
            }
            try emit(c, a, w, o, null, argv, &idx, stuck_long, usage.items, opts.items, false);
        }
    }
    try w.writeAll(" --");
    for (rest.items) |r| {
        try w.writeByte(' ');
        try quote(w, r);
    }
    try w.writeByte('\n');
    try c.out.writeAll(out.written());
}

fn emit(c: *Ctx, a: std.mem.Allocator, w: *std.Io.Writer, o: Opt, inline_value: ?Str, argv: Args, idx: *usize, stuck: bool, usage: []const Str, opts: []const Opt, via_long: bool) !void {
    const name_for_err: Str = if (via_long) o.long else &[_]u8{o.short};
    var value: ?Str = inline_value;
    if (o.arg and value == null and !o.optional) {
        if (idx.* + 1 < argv.len) {
            idx.* += 1;
            value = argv[idx.*];
        } else {
            if (via_long) try c.err.print("error: option `{s}' requires a value\n", .{name_for_err}) else try c.err.print("error: switch `{s}' requires a value\n", .{name_for_err});
            try c.err.flush();
            c.exit(129);
        }
    }
    if (!o.arg and inline_value != null) {
        try c.err.print("error: option `{s}' takes no value\n", .{o.long});
        return helpAndExit(c, a, usage, opts, false);
    }
    if (stuck) {
        if (o.long.len != 0) try w.print(" --{s}", .{o.long}) else try w.print(" -{c}", .{o.short});
        if (value) |v| {
            try w.writeByte(if (o.long.len != 0) '=' else ' ');
            try quote(w, v);
        }
        return;
    }
    if (o.short != 0) try w.print(" -{c}", .{o.short}) else try w.print(" --{s}", .{o.long});
    if (value) |v| {
        try w.writeByte(' ');
        try quote(w, v);
    }
}

fn helpAndExit(c: *Ctx, a: std.mem.Allocator, usage: []const Str, opts: []const Opt, to_stdout_heredoc: bool) !void {
    if (to_stdout_heredoc) {
        try c.out.writeAll("cat <<\\EOF\n");
        try usageText(a, usage, opts, c.out);
        try c.out.writeAll("EOF\n");
    } else {
        try usageText(a, usage, opts, c.err);
    }
    try c.out.flush();
    try c.err.flush();
    c.exit(129);
}
