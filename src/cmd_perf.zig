const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Graph = @import("maint.zig").Graph;
const Str = []const u8;
const Args = []const [:0]const u8;
const eq = @import("transport.zig").eq;
const starts = @import("transport.zig").starts;

pub fn run(c: *Ctx, cmd: Str, args: Args) void {
    execute(c, cmd, args) catch |e| switch (e) {
        error.NoPacks, error.InvalidMidx => c.exit(1),
        else => c.die("{s}: {t}", .{ cmd, e }),
    };
}
fn execute(c: *Ctx, cmd: Str, args: Args) !void {
    if (eq(cmd, "for-each-repo")) return each(c, args);
    var r = c.openRepo();
    defer r.deinit();
    var g: Graph = .{ .c = c, .r = &r };
    if (eq(cmd, "multi-pack-index")) return @import("midx_store.zig").run(&g, args);
    if (eq(cmd, "unpack-file")) return unpack(&g, args);
    if (eq(cmd, "maintenance")) return @import("perf_maintenance.zig").run(&g, args);
    if (eq(cmd, "pack-redundant")) return @import("perf_redundant.zig").run(&g, args);
    return error.UnknownCommand;
}

pub fn child(c: *Ctx, words: []const Str) !u8 {
    const exe = try std.process.executablePathAlloc(c.io, c.gpa);
    const argv = try std.mem.concat(c.gpa, Str, &.{ &.{exe}, words });
    var proc = try std.process.spawn(c.io, .{ .argv = argv, .environ_map = c.env });
    return switch (try proc.wait(c.io)) {
        .exited => |code| code,
        else => 128,
    };
}

fn each(c: *Ctx, args: Args) !void {
    var i: usize = 0;
    const key = if (args.len > 0 and starts(args[0], "--config=")) args[0][9..] else if (args.len > 1 and eq(args[0], "--config")) blk: {
        i += 1;
        break :blk args[i];
    } else c.die("missing --config=<config>", .{});
    i += 1;
    if (i < args.len and eq(args[i], "--")) i += 1;
    const config = @import("config.zig");
    const first = std.mem.indexOfScalar(u8, key, '.') orelse c.usage("git for-each-repo --config=<config> [--] <arguments>");
    const last = std.mem.lastIndexOfScalar(u8, key, '.').?;
    if (first == 0 or last + 1 == key.len or !std.ascii.isAlphabetic(key[last + 1])) c.exit(129);
    for (key, 0..) |ch, j| if ((j < first or j > last) and !config.nameChar(ch)) c.exit(129);
    var failure: @import("repo.zig").OpenFailure = .{};
    const repo = @import("repo.zig").open(c.io, c.gpa, c.env, &failure) catch |e| if (e == error.NotARepository) null else return e;
    const cfg = try @import("cmd_config.zig").read(c, if (repo) |*r| r else null);
    var argv: std.ArrayList(Str) = .empty;
    try argv.appendSlice(c.gpa, &.{ "-C", "" });
    for (args[i..]) |arg| try argv.append(c.gpa, arg);
    for (cfg.entries.items) |e| {
        if (!config.sameSection(e.section, key[0..last]) or !std.ascii.eqlIgnoreCase(e.key, key[last + 1 ..])) continue;
        if (e.implicit) {
            try c.err.print("error: missing value for '{s}'\n", .{key});
            c.exit(129);
        }
        argv.items[1] = if (starts(e.value, "~/")) try std.fs.path.join(c.gpa, &.{ c.env.get("HOME") orelse return error.NoHome, e.value[2..] }) else e.value;
        const rc = try child(c, argv.items);
        if (rc != 0) c.exit(rc);
    }
}

fn unpack(g: *Graph, args: Args) !void {
    const c = g.c;
    if (args.len != 1) c.usage("git unpack-file <blob>");
    const id = @import("refs.zig").resolve(g.r, args[0], c.err) catch c.die("Not a valid object name {s}", .{args[0]});
    const obj = g.r.readObject(&id) catch c.die("unable to read blob object {x}", .{id.bytes()});
    if (obj.kind != .blob) c.die("unable to read blob object {x}", .{id.bytes()});
    const cwd = std.Io.Dir.cwd();
    for (0..64) |_| {
        var nonce: [3]u8 = undefined;
        c.io.random(&nonce);
        const name = g.fmt(".merge_file_{x}", .{nonce});
        const f = cwd.createFile(c.io, name, .{ .exclusive = true, .permissions = @import("repo.zig").permissionsFromMode(0o600) }) catch |e| if (e == error.PathAlreadyExists) continue else return e;
        defer f.close(c.io);
        errdefer cwd.deleteFile(c.io, name) catch {};
        try f.writeStreamingAll(c.io, obj.data);
        return c.out.print("{s}\n", .{name});
    }
    return error.PathAlreadyExists;
}
