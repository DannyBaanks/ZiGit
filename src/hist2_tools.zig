//! History commands operating on revision ranges, tag objects and FETCH_HEAD.
const std = @import("std");
const mem = std.mem;
const State = @import("cmd_index.zig").State;
const Args = @import("cmd_hist2.zig").Args;
const Str = []const u8;
const branch = @import("checkout_branch.zig");
const co = @import("cmd_checkout.zig");
const diff = @import("diff.zig");
const log = @import("log.zig");
const refs = @import("refs.zig");
const object = @import("object.zig");
const Oid = object.Oid;
const merge = @import("merge.zig");
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const fmt = branch.fmt;

pub fn whatchanged(s: *State, args: Args) !void {
    var forward: std.ArrayList([:0]const u8) = .empty;
    const a = s.ctx.gpa;
    var raw = true;
    for (args) |v| {
        if (eq(v, "--")) break;
        for ([_]Str{ "--stat", "--shortstat", "--numstat", "--name-only", "--name-status", "-p", "--patch", "--raw", "--summary" }) |flag| {
            if (eq(v, flag)) raw = false;
        }
    }
    try forward.append(a, "--no-merges");
    if (raw) try forward.append(a, "--raw");
    try forward.appendSlice(a, args);
    @import("cmd_log.zig").run(s.ctx, forward.items, false);
}

fn upstream(s: *State) !?Str {
    const section = fmt(s, "branch.{s}", .{try branch.current(s) orelse return null});
    const dst = s.cfg.get(section, "merge") orelse return null;
    const remote = s.cfg.get(section, "remote") orelse "origin";
    if (eq(remote, ".")) return dst;
    if (!starts(dst, "refs/heads/")) return null;
    return fmt(s, "refs/remotes/{s}/{s}", .{ remote, dst[11..] });
}

fn compact(h: *std.crypto.hash.Sha1, text: Str) void {
    for (text) |c| if (!std.ascii.isWhitespace(c)) h.update(&.{c});
}

// Private equivalence key, not an externally displayed patch-id. Ignore hunk
// positions and whitespace but retain context, path, mode and binary identity.
fn patchKey(s: *State, rec: *const log.Record) ![20]u8 {
    const a = s.ctx.gpa;
    const before = try merge.tree(s, if (rec.parents.len == 0) null else rec.parents[0]);
    const after = try merge.tree(s, rec.tree);
    var h = std.crypto.hash.Sha1.init(.{});
    for (try co.unionPaths(s, &.{ before, after })) |path| {
        const old = before.find(path);
        const new = after.find(path);
        if (co.same(old, new)) continue;
        compact(&h, path);
        var data: [2]Str = .{ "", "" };
        var bin = false;
        for ([_]?*@import("index.zig").Entry{ old, new }, 0..) |entry, i| {
            const mode = if (entry) |e| e.stat.mode else 0;
            h.update(mem.asBytes(&mode));
            if (entry) |e| {
                if (mode == 0o160000) {
                    bin = true;
                    continue;
                }
                data[i] = (try s.repo.readObject(&e.oid)).data;
                bin = bin or diff.binary(data[i]);
            }
        }
        if (bin) {
            if (old) |e| h.update(merge.hex(s, e.oid));
            if (new) |e| h.update(merge.hex(s, e.oid));
            continue;
        }
        var out: std.Io.Writer.Allocating = .init(a);
        try (try diff.compare(a, data[0], data[1], .{})).unified(&out.writer, .{});
        var lines = mem.splitScalar(u8, out.written(), '\n');
        while (lines.next()) |line| {
            if (!starts(line, "@@") and !starts(line, "\\ ")) compact(&h, line);
        }
    }
    return h.finalResult();
}
pub fn cherry(s: *State, args: Args) !void {
    const usage = "git cherry [-v] [<upstream> [<head> [<limit>]]]\n\n    --[no-]abbrev[=<n>]   use <n> digits to display object names\n    -v, --[no-]verbose    be verbose\n";
    var verbose = false;
    var width: usize = 64;
    var names: [3]Str = .{ "", "HEAD", "" };
    var n: usize = 0;
    for (args) |v| {
        if (eq(v, "-v") or eq(v, "--verbose")) {
            verbose = true;
        } else if (eq(v, "--no-verbose")) {
            verbose = false;
        } else if (eq(v, "--abbrev")) {
            width = @import("pack_store.zig").autoWidth(s.repo);
        } else if (eq(v, "--no-abbrev")) {
            width = 64;
        } else if (starts(v, "--abbrev=")) {
            width = try std.fmt.parseInt(usize, v[9..], 10);
        } else if (starts(v, "-") or n == 3) s.ctx.usage(usage) else {
            names[n] = v;
            n += 1;
        }
    }
    if (n == 0) names[0] = try upstream(s) orelse {
        try s.ctx.err.writeAll("Could not find a tracked remote branch, please specify <upstream> manually.\n");
        s.ctx.usage(usage);
    };
    var ids: [3]Oid = undefined;
    for (names[0..@max(n, 2)], 0..) |name, i| ids[i] = branch.commit(s, name) catch return s.fatal("unknown commit {s}", .{name});
    var other = log.Walker{ .repo = s.repo };
    try other.include(ids[0]);
    try other.exclude(ids[1]);
    var patches: std.AutoHashMapUnmanaged([20]u8, void) = .empty;
    for (try other.walk(.{ .merges = false })) |rec| try patches.put(s.ctx.gpa, try patchKey(s, rec), {});
    var walk = log.Walker{ .repo = s.repo };
    try walk.include(ids[1]);
    try walk.exclude(ids[0]);
    if (n == 3) try walk.exclude(ids[2]);
    for (try walk.walk(.{ .reverse = true, .merges = false })) |rec| {
        const found = patches.count() != 0 and patches.contains(try patchKey(s, rec));
        var buf: [64]u8 = undefined;
        try s.ctx.out.print("{c} {s}", .{ @as(u8, if (found) '-' else '+'), refs.abbrev(s.repo, rec.oid, width, &buf) });
        if (verbose) try s.ctx.out.print(" {s}", .{(try log.Message.parse(s.ctx.gpa, rec.message)).subject});
        try s.ctx.out.writeByte('\n');
    }
}
