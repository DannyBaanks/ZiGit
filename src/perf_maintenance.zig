const std = @import("std");
const Graph = @import("maint.zig").Graph;
const refs = @import("refs.zig");
const cfg = @import("cmd_config.zig");
const maint = @import("cmd_maint.zig");
const midx = @import("midx_store.zig");
const eq = @import("transport.zig").eq;
const starts = @import("transport.zig").starts;
const Str = []const u8;
const Args = []const [:0]const u8;
const Task = enum { @"pack-refs", @"loose-objects", @"incremental-repack", gc, @"commit-graph" };

fn register(g: *Graph, args: Args, add: bool) !void {
    const c = g.c;
    var file: ?Str = null;
    var force = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--force") and !add) force = true else if (eq(arg, "--config-file") and i + 1 < args.len) {
            i += 1;
            file = args[i];
        } else if (starts(arg, "--config-file=")) file = arg[14..] else return error.BadOption;
    }
    const conf = try cfg.read(c, g.r);
    const bare = refs.boolean(conf.get("core", "bare"), false);
    const root = if (bare) g.r.path else g.r.gitfile_root orelse std.fs.path.dirname(g.r.path) orelse return error.NoWorktree;
    const path = try std.Io.Dir.cwd().realPathFileAlloc(c.io, root, c.gpa);
    var invalid = false;
    for (conf.entries.items) |e| if (eq(e.name, "maintenance.repo") and e.implicit) {
        try c.err.writeAll("error: missing value for 'maintenance.repo'\n");
        invalid = true;
        break;
    };
    if (add) {
        const local = g.fmt("{s}/config", .{@import("attr.zig").commonPath(g.r)});
        try cfg.setFile(c, local, "maintenance.auto", "false");
        if (conf.get("maintenance", "strategy") == null) try cfg.setFile(c, local, "maintenance.strategy", "incremental");
    }
    var argv: std.ArrayList(Str) = .empty;
    try argv.append(c.gpa, "config");
    if (file) |p| try argv.appendSlice(c.gpa, &.{ "--file", p }) else try argv.append(c.gpa, "--global");
    if (add) try argv.appendSlice(c.gpa, &.{ "--fixed-value", "--replace-all", "maintenance.repo", path, path }) else try argv.appendSlice(c.gpa, &.{ "--fixed-value", "--unset-all", "maintenance.repo", path });
    const rc = if (invalid and !add) 5 else try @import("cmd_perf.zig").child(c, argv.items);
    if (!add and (rc == 5 or rc == 1)) {
        if (!force) c.die("repository '{s}' is not registered", .{path});
    } else if (rc != 0) return error.ConfigFailed;
}

fn loose(g: *Graph, threshold: i64) !void {
    try g.inventory();
    var count: usize = 0;
    for (g.nodes.values()) |n| if (n.loose != null) {
        count += 1;
    };
    if (threshold == 0 or count < threshold) return;
    var ids: std.Io.Writer.Allocating = .init(g.c.gpa);
    var added: usize = 0;
    const d = g.r.commonDir();
    for (g.nodes.keys(), g.nodes.values()) |id, n| {
        const path = n.loose orelse continue;
        if (n.in_pack) {
            try d.deleteFile(g.c.io, path);
            d.deleteDir(g.c.io, std.fs.path.dirname(path).?) catch {};
        } else if (added < 50000) {
            try ids.writer.print("{x}\n", .{id.bytes()});
            added += 1;
        }
    }
    if (added != 0) {
        const result = try maint.writePack(g, ids.written(), false, "loose");
        try g.c.out.print("{x}\n", .{result.pack.sum.bytes()});
        try g.c.out.flush();
    }
}

fn task(g: *Graph, t: Task, auto: bool, conf: *const @import("config.zig").Config) !void {
    const section = g.fmt("maintenance.{s}", .{@tagName(t)});
    const threshold = if (auto) try std.fmt.parseInt(i64, conf.get(section, "auto") orelse switch (t) {
        .@"loose-objects" => "100",
        .@"incremental-repack" => "10",
        .@"commit-graph" => "100",
        else => "-1",
    }, 10) else -1;
    switch (t) {
        .gc => try maint.execute(g, .gc, if (auto) &.{"--auto"} else &.{}),
        .@"pack-refs" => if (!auto) try maint.execute(g, .@"pack-refs", &.{ "--all", "--prune" }),
        .@"loose-objects" => try loose(g, threshold),
        .@"commit-graph" => {
            if (threshold == 0 or !refs.boolean(conf.get("core", "commitgraph"), true)) return;
            if (threshold > 0) {
                try g.inventory();
                try g.roots(false);
                try g.walk();
                var count: usize = 0;
                for (g.nodes.values()) |n| if (n.live and n.kind == .commit) {
                    count += 1;
                };
                if (count < threshold) return;
            }
            try @import("export_graph.zig").run(g.c, &.{ "write", "--reachable" });
        },
        .@"incremental-repack" => {
            if (threshold == 0) return;
            try g.inventory();
            if (g.packs.items.len == 0 or g.packs.items.len < threshold) return;
            try midx.run(g, &.{"write"});
            var clean: Graph = .{ .c = g.c, .r = g.r };
            try midx.run(&clean, &.{"expire"});
            var sizes: [2]u64 = .{ 0, 0 };
            for (g.packs.items) |p| {
                const st = g.r.commonDir().statFile(g.c.io, g.fmt("{s}.pack", .{p.base}), .{}) catch continue;
                sizes[1] = @max(sizes[1], @min(st.size, sizes[0]));
                sizes[0] = @max(sizes[0], st.size);
            }
            if (sizes[1] != 0) try midx.run(g, &.{ "repack", try std.fmt.allocPrintSentinel(g.c.gpa, "--batch-size={d}", .{@min(sizes[1] +| 1, 2147483647)}, 0) });
        },
    }
}
pub fn run(g: *Graph, args: Args) !void {
    const c = g.c;
    const usage = "git maintenance <subcommand>";
    if (args.len == 0) {
        try c.err.writeAll("error: need a subcommand\n");
        c.usage(usage);
    }
    const sub = args[0];
    if (eq(sub, "-h")) {
        try c.out.writeAll("usage: " ++ usage ++ "\n");
        c.exit(129);
    }
    if (eq(sub, "start") or eq(sub, "stop")) c.die("maintenance scheduling is not supported", .{});
    if (eq(sub, "register") or eq(sub, "unregister")) return register(g, args[1..], eq(sub, "register"));
    if (!eq(sub, "run")) {
        try c.err.print("error: unknown subcommand: `{s}'\n", .{sub});
        c.usage(usage);
    }
    var auto = false;
    var tasks: std.ArrayList(Task) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const s = args[i];
        if (eq(s, "--quiet") or eq(s, "--no-quiet")) continue;
        if (eq(s, "--auto")) {
            auto = true;
            continue;
        }
        const name = if (starts(s, "--task=")) s[7..] else if (eq(s, "--task") and i + 1 < args.len) blk: {
            i += 1;
            break :blk args[i];
        } else c.usage(usage);
        const t = std.meta.stringToEnum(Task, name) orelse {
            try c.err.print("error: '{s}' is not a valid task\n", .{name});
            c.exit(129);
        };
        if (std.mem.indexOfScalar(Task, tasks.items, t) != null) {
            try c.err.print("error: task '{s}' cannot be selected multiple times\n", .{name});
            c.exit(129);
        }
        try tasks.append(c.gpa, t);
    }
    const conf = try cfg.read(c, g.r);
    if (tasks.items.len == 0) for (std.enums.values(Task)) |t| {
        if (refs.boolean(conf.get(g.fmt("maintenance.{s}", .{@tagName(t)}), "enabled"), t == .gc)) try tasks.append(c.gpa, t);
    };
    var lock = maint.lock(g, "objects/maintenance") catch |e| if (e == error.PathAlreadyExists) return else return e;
    defer lock.deinit(c.io);
    for (tasks.items) |t| {
        var work: Graph = .{ .c = c, .r = g.r };
        try task(&work, t, auto, &conf);
    }
}
