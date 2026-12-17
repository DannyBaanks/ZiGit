const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const output = @import("diff_output.zig");
const File = output.File;
const Change = output.Change;
const Bytes = []const u8;
const Args = []const [:0]const u8;
const Dir = std.Io.Dir;
fn eq(x: Bytes, y: Bytes) bool {
    return std.mem.eql(u8, x, y);
}
fn value(arg: Bytes, prefix: Bytes) ?Bytes {
    return if (std.mem.startsWith(u8, arg, prefix)) arg[prefix.len..] else null;
}
fn number(s: Bytes) !usize {
    return std.fmt.parseInt(u31, s, 10) catch return error.Usage;
}

pub fn run(ctx: *Ctx, cmd: Bytes, args: Args) void {
    var s = State{ .ctx = ctx, .cmd = cmd, .out = .{ .a = ctx.gpa, .w = ctx.out } };
    s.execute(args) catch |err| switch (err) {
        error.Usage => ctx.usage("git diff [<options>] [<commit> [<commit>]] [--] [<path>...]"),
        error.Reported => ctx.exit(1),
        else => ctx.die("diff: {t}", .{err}),
    };
    if (s.different and s.exit_code) ctx.exit(1);
}

const State = struct {
    ctx: *Ctx,
    cmd: Bytes,
    out: output.Output,
    operands: std.ArrayList(Bytes) = .empty,
    paths: std.ArrayList(Bytes) = .empty,
    no_index: bool = false,
    quiet: bool = false,
    reverse: bool = false,
    exit_code: bool = false,
    different: bool = false,
    explicit: bool = false,

    fn parse(s: *State, args: Args) !void {
        const o = &s.out;
        if (!eq(s.cmd, "diff")) o.raw_len = 64;
        var literal = false;
        for (args) |arg| {
            if (literal) {
                try s.paths.append(s.ctx.gpa, arg);
                continue;
            }
            if (eq(arg, "--")) {
                literal = true;
                continue;
            }
            if (arg.len < 2 or arg[0] != '-') {
                try s.operands.append(s.ctx.gpa, arg);
                continue;
            }
            if (eq(arg, "--no-index")) {
                s.no_index = true;
                s.exit_code = true;
            } else if (eq(arg, "--quiet")) {
                s.quiet = true;
                s.exit_code = true;
            } else if (eq(arg, "--exit-code")) s.exit_code = true else if (eq(arg, "--no-color") or eq(arg, "--color=never") or eq(arg, "--no-renames")) continue else if (eq(arg, "--no-prefix")) {
                o.src = "";
                o.dst = "";
            } else if (value(arg, "--src-prefix=")) |v| o.src = v else if (value(arg, "--dst-prefix=")) |v| o.dst = v else if (eq(arg, "--text")) o.text = true else if (eq(arg, "--minimal") or eq(arg, "--diff-algorithm=minimal")) o.lines.minimal = true else if (eq(arg, "--diff-algorithm=myers") or eq(arg, "--diff-algorithm=default")) o.lines.minimal = false else if (eq(arg, "--no-indent-heuristic")) o.lines.indent = false else if (eq(arg, "--indent-heuristic")) o.lines.indent = true else if (value(arg, "--inter-hunk-context=")) |v| o.lines.inter = try number(v) else if (eq(arg, "--full-index")) o.full = true else if (eq(arg, "--abbrev")) o.raw_len = o.abbrev else if (value(arg, "--abbrev=")) |v| {
                o.abbrev = std.math.clamp(try number(v), 4, 64);
                o.raw_len = o.abbrev;
            } else if (arg[1] != '-') {
                for (arg[1..], 2..) |c, next| switch (c) {
                    'z' => o.zero = true,
                    'R' => s.reverse = !s.reverse,
                    'a' => o.text = true,
                    's' => {
                        s.explicit = true;
                        o.fmt = .{};
                    },
                    'u', 'p' => o.fmt.patch = true,
                    'U' => {
                        o.fmt.patch = true;
                        if (next < arg.len) o.lines.context = try number(arg[next..]);
                        break;
                    },
                    else => return error.Usage,
                };
            } else if (eq(arg, "--raw")) o.fmt.raw = true else if (eq(arg, "--name-only")) o.fmt.names = true else if (eq(arg, "--name-status")) o.fmt.status = true else if (eq(arg, "--no-patch")) {
                s.explicit = true;
                o.fmt = .{};
            } else if (eq(arg, "--patch") or eq(arg, "--unified")) o.fmt.patch = true else if (eq(arg, "--patch-with-raw")) {
                o.fmt.raw = true;
                o.fmt.patch = true;
            } else if (value(arg, "--unified=")) |v| {
                o.lines.context = try number(v);
                o.fmt.patch = true;
            } else return error.Usage;
        }
        if (!s.explicit and std.meta.eql(o.fmt, output.Formats{})) {
            if (eq(s.cmd, "diff")) o.fmt.patch = true else o.fmt.raw = true;
        }
        if (s.reverse) std.mem.swap(Bytes, &o.src, &o.dst);
    }

    fn disk(s: *State, path: Bytes) !File {
        if (eq(path, "/dev/null")) return File.missing(path, .sha1);
        if (eq(path, "-")) return File.disk("-", 0o100644, .sha1, s.ctx.readStdin());
        const cwd = Dir.cwd();
        const io = s.ctx.io;
        const a = s.ctx.gpa;
        const st = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch {
            try s.ctx.err.print("error: Could not access '{s}'\n", .{path});
            return error.Reported;
        };
        if (st.kind == .sym_link) {
            const buf = try a.alloc(u8, std.fs.max_path_bytes);
            return File.disk(path, 0o120000, .sha1, buf[0..try cwd.readLink(io, path, buf)]);
        }
        if (st.kind != .file) return error.UnsupportedFile;
        const data = try cwd.readFileAlloc(io, path, a, .unlimited);
        return File.disk(path, if (st.permissions.toMode() & 0o100 != 0) 0o100755 else 0o100644, .sha1, data);
    }

    fn display(s: *State, changes: []Change) !void {
        if (changes.len == 0) return;
        s.different = true;
        if (s.quiet) return;
        if (s.reverse) for (changes) |*c| std.mem.swap(File, &c.old, &c.new);
        try s.out.show(changes);
    }

    fn execute(s: *State, args: Args) !void {
        try s.parse(args);
        if (s.no_index) {
            try s.operands.appendSlice(s.ctx.gpa, s.paths.items);
            const paths = s.operands.items;
            if (paths.len != 2) return error.Usage;
            var c = Change{ .old = try s.disk(paths[0]), .new = try s.disk(paths[1]) };
            if (!c.same()) try s.display((&c)[0..1]);
            return;
        }
        return error.Usage;
    }
};
