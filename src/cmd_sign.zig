const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const refs = @import("refs.zig");
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
pub fn run(c: *Ctx, cmd: Str, args: []const [:0]const u8) !void {
    if (eq(cmd, "merge-index") or eq(cmd, "merge-one-file")) return @import("sign_tools.zig").mergeIndex(c, args, null, eq(cmd, "merge-one-file"));
    if (eq(cmd, "difftool") or eq(cmd, "mergetool")) return @import("sign_tools.zig").tools(c, args, eq(cmd, "mergetool")) catch |e| {
        if (e == error.ToolFailed) c.exit(128);
        return e;
    };
    if (eq(cmd, "column")) return @import("sign_front.zig").column(c, args);
    if (eq(cmd, "request-pull")) return @import("sign_front.zig").request(c, args);
    if (eq(cmd, "hook")) return @import("sign_hooks.zig").command(c, args);
    if (eq(cmd, "check-mailmap")) return @import("sign_mailmap.zig").check(c, args);
    var r = c.openRepo();
    const cfg = try @import("cmd_config.zig").read(c, &r);
    const tag = eq(cmd, "verify-tag");
    const kind: Str = if (tag) "tag" else "commit";
    var raw = false;
    var verbose = false;
    var format: ?Str = null;
    var names: std.ArrayList(Str) = .empty;
    var opts = true;
    for (args) |v| {
        if (opts and eq(v, "--")) opts = false else if (opts and eq(v, "--raw")) raw = true else if (opts and (eq(v, "-v") or eq(v, "--verbose"))) verbose = true else if (opts and tag and std.mem.startsWith(u8, v, "--format=")) format = v[9..] else if (opts and v.len > 0 and v[0] == '-') c.usage(cmd) else try names.append(c.gpa, v);
    }
    if (names.items.len == 0) c.usage(cmd);
    var failed = false;
    for (names.items) |name| {
        const id = refs.resolve(&r, name, null) catch {
            try c.err.print("error: {s} '{s}' not found.\n", .{ kind, name });
            failed = true;
            continue;
        };
        const obj = try r.readObject(&id);
        if (obj.kind != if (tag) @as(@import("object.zig").Kind, .tag) else .commit) {
            try c.err.print("error: {s}: cannot verify a non-{s} object of type {t}.\n", .{ name, kind, obj.kind });
            failed = true;
            continue;
        }
        const result = try @import("sign.zig").verify(c, &r, &cfg, id);
        if (!result.valid) failed = true;
        if (format) |f| {
            if (std.mem.indexOf(u8, f, "%(rest)") != null) c.die("unknown field name: rest", .{});
            if (result.valid) {
                const i = std.mem.indexOf(u8, obj.data, "\ntag ") orelse return error.BadTag;
                const value = std.mem.sliceTo(obj.data[i + 5 ..], '\n');
                try c.out.print("{s}\n", .{try std.mem.replaceOwned(u8, c.gpa, f, "%(tag)", value)});
            }
        } else {
            if (verbose) try c.out.writeAll(result.payload);
            if (tag and result.payload.len == 0) try c.err.writeAll("error: no signature found\n");
            try c.err.writeAll(if (raw) result.raw else result.text);
        }
    }
    if (failed) c.exit(1);
}
