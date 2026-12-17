const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const ci = @import("cmd_index.zig");
const State = ci.State;
const index = @import("index.zig");
const wt = @import("worktree.zig");
const sub = @import("sub.zig");
const store = @import("sub_store.zig");
const Module = sub.Module;
const branch = @import("checkout_branch.zig");
const fmt = branch.fmt;
const eq = wt.eq;
const starts = wt.starts;
const Str = []const u8;
const Args = []const [:0]const u8;
const head = @import("scale_gitlink.zig").head;
const cwd = std.Io.Dir.cwd;

pub fn run(c: *Ctx, cmd: Str, args: Args) void {
    var r = c.openRepo();
    const here = std.process.currentPathAlloc(c.io, c.gpa) catch c.die("cannot get cwd", .{});
    var s = ci.initState(c, &r, here) catch |e| c.die("{t}", .{e});
    execute(&s, cmd, args) catch |e| switch (e) {
        error.Reported => c.exit(128),
        error.Refused => c.exit(1),
        error.Usage => {
            c.err.writeAll("usage: git submodule [--quiet] [--cached] [<command>]\n") catch {};
            c.exit(1);
        },
        else => c.die("submodule: {t}", .{e}),
    };
    c.exit(s.code);
}

pub const Options = struct {
    op: Str = "status",
    quiet: bool = false,
    cached: bool = false,
    force: bool = false,
    all: bool = false,
    recursive: bool = false,
    init: bool = false,
    remote: bool = false,
    no_fetch: bool = false,
    reset: bool = false,
    files: bool = false,
    limit: usize = std.math.maxInt(usize),
    method: ?Str = null,
    name: ?Str = null,
    tracking: ?Str = null,
    args: Args = &.{},
    fn parse(args: Args) !Options {
        var o = Options{};
        var i: usize = 0;
        var explicit = false;
        while (i < args.len) : (i += 1) {
            const v = args[i];
            if (eq(v, "--quiet") or eq(v, "-q")) o.quiet = true else if (eq(v, "--cached")) o.cached = true else if (!explicit) {
                if (starts(v, "-")) return error.Usage;
                o.op = v;
                explicit = true;
            } else if (eq(v, "--")) {
                i += 1;
                break;
            } else if (!starts(v, "-")) break else if (eq(v, "-f") or eq(v, "--force")) o.force = true else if (eq(v, "--recursive")) o.recursive = true else if (eq(v, "--init")) o.init = true else if (eq(v, "--remote")) o.remote = true else if (eq(v, "--no-fetch") or eq(v, "-N")) o.no_fetch = true else if (eq(v, "--all")) o.all = true else if (eq(v, "--files")) o.files = true else if (eq(v, "--default") or eq(v, "-d")) o.reset = true else if (eq(v, "--checkout") or eq(v, "--rebase") or eq(v, "--merge")) o.method = v[2..] else if (starts(v, "--branch=")) o.tracking = v[9..] else if (starts(v, "--name=")) o.name = v[7..] else if (eq(v, "--branch") or eq(v, "-b") or eq(v, "--name") or eq(v, "-n") or eq(v, "--summary-limit")) {
                i += 1;
                if (i == args.len) return error.Usage;
                if (eq(v, "--name")) o.name = args[i] else if (eq(v, "--branch") or eq(v, "-b")) o.tracking = args[i] else o.limit = std.fmt.parseInt(usize, args[i], 10) catch return error.Usage;
            } else return error.Usage;
        }
        o.args = args[i..];
        if (eq(o.op, "absorbgitdirs")) o.recursive = true;
        return o;
    }
};

fn execute(s: *State, cmd: Str, args: Args) !void {
    if (args.len == 1 and eq(args[0], "-h")) return s.ctx.out.writeAll("usage: git submodule [--quiet] [--cached] [<command>]\n");
    const o = try Options.parse(args);
    s.cfg = try @import("cmd_config.zig").read(s.ctx, s.repo);
    try sub.loadIndex(s);
    const modules = try sub.Modules.load(s);
    if (eq(o.op, "add")) return store.add(s, modules, o);
    if (eq(o.op, "is-active") and eq(cmd, "submodule--helper") and o.args.len == 1) {
        const m = modules.find(o.args[0]) orelse return error.Refused;
        if (!try m.active(s)) return error.Refused;
        return;
    }
    if (eq(o.op, "set-branch") or eq(o.op, "set-url")) {
        const url = eq(o.op, "set-url");
        if (if (url) o.args.len != 2 else o.args.len != 1 or o.reset == (o.tracking != null)) return error.Usage;
        const p = std.mem.trimEnd(u8, try s.normalize(o.args[0]), "/");
        var m = modules.find(p) orelse return missing(s, p);
        const file = try s.workPath(".gitmodules");
        if (!url) return sub.set(s, file, m.key(s, "branch"), o.tracking);
        if (starts(o.args[1], "-")) return error.Usage;
        try sub.checkPath(s, p);
        m.url = o.args[1];
        try sub.set(s, file, m.key(s, "url"), m.url);
        return sync(s, m, p, o);
    }
    if (eq(o.op, "deinit")) {
        if (!o.all and o.args.len == 0) return s.fatal("Use '--all' if you really want to deinitialize all submodules", .{});
        if (o.all and o.args.len > 0) return s.fatal("pathspec and --all are incompatible", .{});
    }
    for ([_]Str{ "init", "status", "sync", "foreach", "deinit", "absorbgitdirs", "update" }) |op| {
        if (eq(o.op, op)) return visit(s, modules, o, "", 0);
    }
    return error.Usage;
}
fn missing(s: *State, path: Str) error{Reported} {
    return s.fatal("no submodule mapping found in .gitmodules for path '{s}'", .{path});
}
fn noUrl(s: *State, path: Str) error{Reported} {
    return s.fatal("No url found for submodule path '{s}' in .gitmodules", .{path});
}

fn select(s: *State, args: Args) ![]const Str {
    var selected: wt.Names = .empty;
    for (args) |arg| {
        const p = std.mem.trimEnd(u8, try s.normalize(arg), "/");
        if (s.idx.find(p) == null and !try wt.trackedBelow(s, p)) {
            try s.ctx.err.print("error: pathspec '{s}' did not match any file(s) known to git\n", .{arg});
            return error.Refused;
        }
        try selected.append(s.ctx.gpa, p);
    }
    return selected.items;
}

fn visit(s: *State, modules: sub.Modules, o: Options, prefix: Str, depth: usize) anyerror!void {
    if (depth > 64) return error.ExcessiveRecursion;
    const each = eq(o.op, "foreach");
    const paths = try select(s, if (each) &.{} else o.args);
    const init = o.init or eq(o.op, "init");
    if (init) {
        for (s.idx.entries.items) |e| {
            if (e.stat.mode != 0o160000 or e.stage != 0 or !wt.selected(paths, e.path)) continue;
            const m = modules.find(e.path) orelse return noUrl(s, e.path);
            try sub.checkPath(s, e.path);
            if (paths.len == 0 and s.cfg.get("submodule", "active") != null and !try m.active(s)) continue;
            try register(s, m, o, fmt(s, "{s}{s}", .{ prefix, e.path }));
        }
        if (eq(o.op, "init")) return;
        s.cfg = try @import("cmd_config.zig").read(s.ctx, s.repo);
    }
    for (s.idx.entries.items) |e| {
        if (e.stat.mode != 0o160000 or !wt.selected(paths, e.path)) continue;
        const display = if (s.prefix.len != 0) try sub.relative(s, s.prefix, e.path) else fmt(s, "{s}{s}", .{ prefix, e.path });
        if (e.stage != 0) {
            if (e.stage == 2 and eq(o.op, "status")) try s.ctx.out.print("U{s} {s}\n", .{ ("0" ** 64)[0..s.repo.algo.hexLen()], display });
            continue;
        }
        const m = modules.find(e.path) orelse {
            if (eq(o.op, "absorbgitdirs")) return s.fatal("could not lookup name for submodule '{s}'", .{e.path});
            if (eq(o.op, "update")) {
                try uninitialized(s, o, display);
                continue;
            }
            if (eq(o.op, "sync") or eq(o.op, "deinit")) continue;
            return missing(s, e.path);
        };
        try sub.checkPath(s, e.path);
        const work = try s.workPath(e.path);
        if (eq(o.op, "status")) {
            const actual = if (try m.active(s)) try head(s, e.path) else null;
            const mark: u8 = if (actual == null) '-' else if (actual.?.eql(e.oid)) ' ' else '+';
            const id = sub.hex(s, if (o.cached) e.oid else actual orelse e.oid);
            if (!o.quiet) {
                try s.ctx.out.print("{c}{s} {s}", .{ mark, id, display });
                if (actual != null) for ([_]Str{ "--tags", "--all", "--always" }) |flag| {
                    const r = try sub.child(s, work, &.{ "describe", flag, id });
                    if (sub.ok(r)) {
                        try s.ctx.out.print(" ({s})", .{std.mem.trimEnd(u8, r.stdout, "\n")});
                        break;
                    }
                };
                try s.ctx.out.writeByte('\n');
            }
            if (actual == null) continue;
        } else if (eq(o.op, "absorbgitdirs")) {
            try store.absorb(s, m, display);
        } else if (eq(o.op, "deinit")) {
            try store.deinit(s, m, e, display, o);
        } else if (each) {
            if (try head(s, e.path) == null) continue;
            try foreach(s, m, e, display, o);
        } else if (eq(o.op, "sync")) {
            if (!try m.active(s)) continue;
            try sync(s, m, display, o);
        } else return error.Usage;
        if (!o.recursive or try head(s, e.path) == null) continue;
        var nested = try @import("transport.zig").open(s.ctx, fmt(s, "{s}/.git", .{work}));
        defer nested.deinit();
        var env = try sub.environment(s);
        var ctx = s.ctx.*;
        ctx.env = &env;
        var child = try ci.initState(&ctx, &nested, work);
        child.root = work;
        child.cfg = try @import("cmd_config.zig").read(&ctx, &nested);
        try sub.loadIndex(&child);
        var next = o;
        if (!each) next.args = &.{};
        try visit(&child, try sub.Modules.load(&child), next, fmt(s, "{s}/", .{display}), depth + 1);
    }
}

fn register(s: *State, m: Module, o: Options, display: Str) !void {
    if (!try m.active(s)) try sub.set(s, sub.configPath(s), m.key(s, "active"), "true");
    if (m.local(s, "url") == null) {
        const url = try sub.resolveUrl(s, m.url orelse return noUrl(s, m.path), true);
        try sub.set(s, sub.configPath(s), m.key(s, "url"), url);
        if (!o.quiet) try s.ctx.err.print("Submodule '{s}' ({s}) registered for path '{s}'\n", .{ m.name, url, display });
    }
    if (m.update) |v| if (m.local(s, "update") == null) try sub.set(s, sub.configPath(s), m.key(s, "update"), v);
}
fn uninitialized(s: *State, o: Options, display: Str) !void {
    if (o.args.len != 0) try s.ctx.err.print("Submodule path '{s}' not initialized\nMaybe you want to use 'update --init'?\n", .{display});
}
fn sync(s: *State, m: Module, display: Str, o: Options) !void {
    if (!try m.active(s)) return;
    const url = try sub.resolveUrl(s, m.url orelse "", false);
    if (!o.quiet) try s.ctx.out.print("Synchronizing submodule url for '{s}'\n", .{display});
    try sub.set(s, sub.configPath(s), m.key(s, "url"), url);
    if (try head(s, m.path) == null) return;
    const work = try s.workPath(m.path);
    var nested = try @import("transport.zig").open(s.ctx, fmt(s, "{s}/.git", .{work}));
    defer nested.deinit();
    var child = try ci.initState(s.ctx, &nested, work);
    const remote = try sub.defaultRemote(&child);
    const value = if (!std.fs.path.isAbsolute(url) and std.mem.indexOfScalar(u8, url, ':') == null and sub.isRelative(m.url orelse "")) try sub.relative(s, work, url) else url;
    try sub.set(s, sub.configPath(&child), fmt(s, "remote.{s}.url", .{remote}), value);
}
fn foreach(s: *State, m: Module, e: index.Entry, display: Str, o: Options) !void {
    if (!o.quiet) try s.ctx.out.print("Entering '{s}'\n", .{display});
    if (o.args.len == 0) return;
    const c = s.ctx;
    var env = try sub.environment(s);
    const argv = try c.gpa.alloc(Str, if (o.args.len == 1) 3 else o.args.len);
    if (o.args.len == 1) {
        try env.put("name", m.name);
        try env.put("sm_path", m.path);
        try env.put("path", m.path);
        try env.put("displaypath", display);
        try env.put("sha1", sub.hex(s, e.oid));
        try env.put("toplevel", s.root);
        argv[0] = "/bin/sh";
        argv[1] = "-c";
        argv[2] = o.args[0];
    } else for (o.args, 0..) |arg, i| {
        argv[i] = arg;
    }
    try c.out.flush();
    try c.err.flush();
    var proc = try std.process.spawn(c.io, .{ .argv = argv, .cwd = .{ .path = try s.workPath(m.path) }, .environ_map = &env });
    const term = try proc.wait(c.io);
    if (term != .exited or term.exited != 0) return s.fatal("run_command returned non-zero status for {s}\n.", .{display});
}
