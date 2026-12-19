//! Low-level strategy commands. The caller owns the commit, refs and
//! MERGE_* state. Only publish the working files and the index here.
const std = @import("std");
const m = @import("merge.zig");
const base = @import("merge_base.zig");
const co = @import("cmd_checkout.zig");
const ci = @import("cmd_index.zig");
const idx = @import("index.zig");
const Batch = @import("merge_store.zig").Batch;
const Oid = @import("object.zig").Oid;
const fmt = @import("checkout_branch.zig").fmt;
const eq = @import("patch.zig").eq;
const State = ci.State;
const Str = []const u8;
const Args = []const [:0]const u8;

pub fn handles(cmd: Str) bool {
    for ([_]Str{ "merge-recursive", "merge-recursive-ours", "merge-recursive-theirs", "merge-subtree", "merge-resolve", "merge-octopus" }) |name| {
        if (eq(cmd, name)) return true;
    }
    return false;
}

pub fn run(s: *State, cmd: Str, args: Args) !void {
    const octopus = eq(cmd, "merge-octopus");
    const script = octopus or eq(cmd, "merge-resolve");
    if (script and args.len == 1 and eq(args[0], "-h")) return s.ctx.out.print("usage: git {s} \n", .{cmd});
    const sep = for (args, 0..) |arg, i| {
        if (eq(arg, "--")) break i;
    } else args.len;
    const tips = args[@min(args.len, sep + 1)..];
    if (script) {
        if (if (octopus) tips.len < 3 else tips.len > 2 or sep == 0) {
            s.code = 2;
            return;
        }
    } else {
        if (args.len < 3) s.ctx.usage(fmt(s, "git {s} <base>... -- <head> <remote> ...", .{cmd}));
        if (tips.len != 2) return s.fatal("not handling anything other than two heads merge.", .{});
    }
    var b = try Batch.begin(s);
    defer b.deinit();
    if (script and tips.len < 2) {
        const target = try co.tree(s, if (tips.len == 0) args[sep - 1] else tips[0]);
        try m.fastForward(&b, try m.tree(s, try base.resolve(s.repo, "HEAD")), target);
        try s.ctx.out.writeAll("Trying simple merge.\n");
        _ = try ci.writeTree(s, &.{});
        return b.finish("", &.{});
    }
    if (script) return simple(&b, args[0..sep], tips, octopus);
    return recursive(&b, args[0..sep], tips, eq(cmd, "merge-subtree"));
}

fn cleanIndex(s: *State, ours: idx.Index, script: bool) !bool {
    const w = if (script) s.ctx.out else s.ctx.err;
    var dirty = false;
    for (try co.unionPaths(s, &.{ s.idx, ours })) |path| {
        if (co.same(s.idx.find(path), ours.find(path))) continue;
        if (!dirty) try w.writeAll(if (script) "Error: Your local changes to the following files would be overwritten by merge\n" else "error: Your local changes to the following files would be overwritten by merge:\n");
        try w.print("{s}{s}\n", .{ if (script) "    " else "  ", path });
        dirty = true;
    }
    if (dirty) s.code = if (script) 2 else 128;
    return !dirty;
}

fn recursive(b: *Batch, args: Args, tips: Args, subtree: bool) !void {
    const s = b.s;
    const a = s.ctx.gpa;
    var ids: std.ArrayList(Oid) = .empty;
    var path: ?Str = if (subtree) "" else null;
    var notes: m.Notices = .empty;
    var opts = m.ApplyOptions{ .write_auto = false, .report_removals = true, .notices = &notes };
    // The historical -ours/-theirs command names are aliases in Git 2.43.
    // The explicit strategy options are what select a side.
    for (args) |arg| {
        if (eq(arg, "--ours")) {
            opts.favor = .ours;
        } else if (eq(arg, "--theirs")) {
            opts.favor = .theirs;
        } else if (eq(arg, "--subtree")) {
            path = "";
        } else if (std.mem.startsWith(u8, arg, "--subtree=")) {
            path = arg[10..];
        } else if (eq(arg, "--no-renames") or eq(arg, "--find-renames")) {
            opts.renames = eq(arg, "--find-renames");
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return s.fatal("unknown option {s}", .{arg});
        } else try ids.append(a, @import("refs.zig").resolve(s.repo, arg, null) catch return s.fatal("could not parse object '{s}'", .{arg}));
    }
    for (s.idx.entries.items) |e| if (e.stage != 0) {
        try s.ctx.err.writeAll("error: Merging is not possible because you have unmerged files.\nhint: Fix them up in the work tree, and then use 'git add/rm <file>'\nhint: as appropriate to mark resolution and make a commit.\n");
        return s.fatal("Exiting because of an unresolved conflict.", .{});
    };
    var heads: [2]Oid = undefined;
    for (tips, &heads) |arg, *id| id.* = @import("refs.zig").resolve(s.repo, arg, null) catch return s.fatal("could not resolve ref '{s}'", .{arg});
    const ours = try m.tree(s, heads[0]);
    if (!try cleanIndex(s, ours, false)) return;
    const common = if (ids.items.len > 0) ids.items else try base.bases(s.repo, &heads, .normal);
    const orig = try base.virtualBase(s, common);
    const theirs = try m.tree(s, heads[1]);
    const aligned = if (path) |p| try @import("merge2_strategy.zig").alignTrees(s, orig.tree, ours, theirs, p) else [2]idx.Index{ orig.tree, theirs };
    if (path != null) {
        var scratch = s.*;
        for (aligned) |shifted| {
            scratch.idx = shifted;
            _ = try ci.writeTree(&scratch, &.{});
        }
    }
    if (try m.equal(s, aligned[0], aligned[1])) return s.ctx.out.writeAll("Already up to date.\n");
    // Check paths the other side changes before writing merge blobs.
    for (try co.unionPaths(s, &aligned)) |name| {
        const old = ours.find(name);
        const incoming = aligned[1].find(name);
        if (co.same(incoming, old) or co.same(incoming, aligned[0].find(name))) continue;
        const st = try s.stat(name, old) orelse continue;
        if (old != null and !try s.changed(old.?.*, st)) continue;
        const err = s.ctx.err;
        try err.print("error: {s} would be overwritten by merge:\n\t{s}\nPlease {s} before you merge.\nAborting\n", .{
            if (old == null) "The following untracked working tree files" else "Your local changes to the following files",
            name,
            if (old == null) "move or remove them" else "commit your changes or stash them",
        });
        return error.Reported;
    }
    const label = if (ids.items.len == 1) "constructed merge base" else orig.label;
    const result = try m.applyFull(s, b, aligned[0], ours, aligned[1], .{ tips[0], label, tips[1] }, opts);
    try rememberResolved(s, aligned[0], ours, aligned[1]);
    for (notes.items) |note| {
        if (eq(note.kind, "CONFLICT (binary)")) {
            try s.ctx.err.writeAll(note.text);
        } else if (eq(note.kind, "CONFLICT (modify/delete)")) {
            try s.ctx.out.writeAll(try std.mem.replaceOwned(u8, a, note.text, ".  Version ", ". Version "));
        } else try s.ctx.out.writeAll(note.text);
    }
    s.code = @intFromBool(result.paths.len != 0);
    try b.finish("", &.{});
}

// Recursive first unpacks the three original paths, then resolves renames.
// REUC describes those initial stages, even for a source that disappeared.
fn rememberResolved(s: *State, orig: idx.Index, ours: idx.Index, theirs: idx.Index) !void {
    for (try co.unionPaths(s, &.{ orig, ours, theirs })) |path| {
        const z = orig.find(path);
        const x = ours.find(path);
        const y = theirs.find(path);
        if (x != null and y != null) {
            if (co.same(x, y) or co.same(x, z) or co.same(y, z)) continue;
        } else if (z == null) continue;
        const resolved = if (s.idx.find(path)) |e| e.* else null;
        if (resolved) |e| {
            if (e.stage != 0) continue;
            _ = s.idx.remove(path);
        }
        try @import("merge_tree.zig").stages(s, &s.idx, .{ z, x, y });
        _ = s.idx.remove(path);
        if (resolved) |e| try s.idx.put(s.ctx.gpa, e);
    }
}

// resolve and octopus perform a pathwise index merge before attempting
// file merges. Keep temporary conflict text out of the object database.
const Conflict = struct { path: Str, data: Str, mode: u32 };
fn temporaryLabel(s: *State) Str {
    var nonce: [3]u8 = undefined;
    s.ctx.io.random(&nonce);
    return fmt(s, ".merge_file_{s}", .{std.fmt.bytesToHex(nonce, .lower)});
}

fn reportConflict(s: *State, path: Str, ancestor: ?*idx.Entry, left: u32, right: u32, content: bool) !void {
    const err = s.ctx.err;
    try err.writeAll("ERROR: ");
    if (content) try err.writeAll("content conflict");
    if (left != right) {
        if (content) try err.writeAll(", ");
        try err.writeAll("permissions conflict: ");
        if (ancestor) |e| try err.print("{o}", .{e.stat.mode});
        try err.print("->{o},{o}", .{ left, right });
    }
    try err.print(" in {s}\n", .{path});
}

// A gitlink update changes only the superproject index. Do not try to
// read or materialize a submodule commit as a blob.
fn indexOnly(old: ?*idx.Entry, next: ?*idx.Entry) bool {
    return old != null and old.?.stat.mode == 0o160000 and next != null and
        (next.?.stage != 0 or next.?.stat.mode == 0o160000);
}

fn simple(b: *Batch, args: Args, tips: Args, octopus: bool) !void {
    const s = b.s;
    const a = s.ctx.gpa;
    const w = s.ctx.out;
    const err = s.ctx.err;
    s.code = 2;
    const head = base.resolve(s.repo, tips[0]) catch {
        try err.print("fatal: Not a valid object name {s}\n", .{tips[0]});
        return;
    };
    var history: std.ArrayList(Oid) = .empty;
    try history.append(a, head);
    var current = try m.tree(s, head);
    if (!try cleanIndex(s, current, true)) return;
    var conflicts: std.ArrayList(Conflict) = .empty;
    var failed = false;
    var ff = true;
    for (tips[1..], 1..) |name, n| {
        const side = base.resolve(s.repo, name) catch {
            try err.print("fatal: Not a valid object name {s}\n", .{name});
            if (octopus) {
                try err.print("Unable to find common commit with {s}\n", .{name});
                s.code = 1;
            }
            return;
        };
        const other = try m.tree(s, side);
        var orig: idx.Index = undefined;
        if (octopus) {
            const ids = try std.mem.concat(a, Oid, &.{ &.{side}, history.items });
            const common = try base.bases(s.repo, ids, .normal);
            if (common.len == 0) {
                try err.print("Unable to find common commit with {s}\n", .{name});
                s.code = 1;
                return;
            }
            if (ff and common.len == 1 and common[0].eql(history.items[0])) {
                try w.print("Fast-forwarding to: {s}\n", .{name});
                // The standalone helper publishes each fast-forward before
                // attempting the next head. A later refusal retains that state.
                try m.replace(b, other, false);
                try b.finish("", &.{});
                if (n + 1 == tips.len) {
                    s.code = 0;
                    return;
                }
                b.* = try Batch.begin(s);
                if (!try cleanIndex(s, other, true)) return;
                current = other;
                history.items[0] = side;
                continue;
            }
            ff = false;
            try history.append(a, side);
            try w.print("Trying simple merge with {s}\n", .{name});
            orig = (try base.virtualBase(s, common)).tree;
        } else {
            orig = try co.tree(s, args[0]);
        }
        const paths = try co.unionPaths(s, &.{ orig, current, other });
        var next = idx.Index{ .version = s.idx.version };
        var automatic = false;
        for (paths) |path| {
            const x = current.find(path);
            const y = other.find(path);
            const z = orig.find(path);
            var chosen = x;
            if (co.same(x, z)) {
                chosen = y;
            } else if (!co.same(x, y) and !co.same(y, z)) {
                automatic = true;
                try @import("merge_tree.zig").stages(s, &next, .{ z, x, y });
                continue;
            }
            if (chosen) |e| try next.put(a, e.*);
        }
        for (paths) |path| {
            const upcoming = next.find(path);
            if (co.same(current.find(path), upcoming)) continue;
            if (indexOnly(current.find(path), upcoming)) continue;
            b.work(path, upcoming, false, true) catch |e| {
                if (e == error.Reported) return;
                return e;
            };
        }
        if (!octopus) try w.writeAll("Trying simple merge.\n");
        if (automatic) {
            try w.writeAll(if (octopus) "Simple merge did not work, trying automatic merge.\n" else "Simple merge failed, trying Automatic merge.\n");
            for (paths) |path| {
                if ((next.find(path) orelse continue).stage == 0) continue;
                const x = current.find(path);
                const y = other.find(path);
                const z = orig.find(path);
                if (x == null or y == null) {
                    try err.print("ERROR: {s}: Not handling case {s} -> {s} -> {s}\n", .{ path, if (z) |e| m.hex(s, e.oid) else "", if (x) |e| m.hex(s, e.oid) else "", if (y) |e| m.hex(s, e.oid) else "" });
                    failed = true;
                    continue;
                }
                const left_mode = x.?.stat.mode;
                const right_mode = y.?.stat.mode;
                if (left_mode == 0o160000 or right_mode == 0o160000 or left_mode == 0o120000 or right_mode == 0o120000) {
                    const kind: Str = if (left_mode == 0o160000 or right_mode == 0o160000) "conflicting submodule" else "symbolic link";
                    try err.print("ERROR: {s}: Not merging {s} changes.\n", .{ path, kind });
                    failed = true;
                    continue;
                }
                if (z == null and x.?.oid.eql(y.?.oid)) {
                    try err.print("ERROR: File {s} added identically in both branches,\nERROR: but permissions conflict {o}->{o}.\n", .{ path, left_mode, right_mode });
                    failed = true;
                    continue;
                }
                if (z == null) try w.print("Added {s} in both, but differently.\n", .{path}) else try w.print("Auto-merging {s}\n", .{path});
                var merged = x.?.*;
                const file = @import("merge_file.zig");
                const l = (try s.repo.readObject(&merged.oid)).data;
                const rdata = (try s.repo.readObject(&y.?.oid)).data;
                const base_id = if (z) |e| e.oid else @import("object.zig").hash(s.repo.algo, .blob, "");
                const ancestor = if (z != null and z.?.stat.mode == 0o160000 or (z == null and !s.repo.hasObject(&base_id))) {
                    try err.print("fatal: unable to read blob object {s}\nerror: Could not stat : No such file or directory\n", .{m.hex(s, base_id)});
                    try reportConflict(s, path, z, left_mode, right_mode, true);
                    failed = true;
                    continue;
                } else (try s.repo.readObject(&base_id)).data;
                const binary = @import("diff.zig").binary;
                if (binary(l) or binary(ancestor) or binary(rdata)) {
                    try err.print("error: Cannot merge binary files: {s}\nERROR: content conflict in {s}\n", .{ temporaryLabel(s), path });
                    failed = true;
                    continue;
                }
                const r = try file.merge(a, l, ancestor, rdata, .{
                    .labels = .{ temporaryLabel(s), temporaryLabel(s), temporaryLabel(s) },
                    .style = file.style(s.cfg.get("merge", "conflictstyle")),
                });
                if (r.conflicts != 0 or z == null or left_mode != right_mode) {
                    try reportConflict(s, path, z, left_mode, right_mode, r.conflicts != 0 or z == null);
                    try conflicts.append(a, .{ .path = path, .data = r.data, .mode = merged.stat.mode });
                    failed = true;
                } else {
                    merged.oid = try s.repo.writeObject(.blob, r.data);
                    try next.put(a, merged);
                }
            }
        }
        current = next;
        if (failed) {
            try err.writeAll("fatal: merge program failed\n");
            if (n + 1 < tips.len) try w.writeAll("Automated merge did not work.\nShould not be doing an octopus.\n");
            s.code = if (n + 1 < tips.len) 2 else 1;
            break;
        }
        if (octopus or !automatic) {
            var scratch = s.*;
            scratch.idx = current;
            _ = try ci.writeTree(&scratch, &.{});
        }
    }
    for (try co.unionPaths(s, &.{ s.idx, current })) |path| {
        const next = current.find(path);
        if (indexOnly(s.idx.find(path), next)) continue;
        if (next != null and next.?.stage != 0) {
            for (conflicts.items) |c| {
                if (!eq(c.path, path)) continue;
                try b.work(path, next, false, true);
                try b.workBytes(path, c.data, c.mode, false);
                break;
            }
        } else {
            try b.work(path, next, false, false);
        }
    }
    s.idx = current;
    if (!failed) s.code = 0;
    try b.finish("", &.{});
}

// Standalone executable entry for the strategy helpers.
pub fn main(init: std.process.Init) !void {
    const cli = @import("main.zig");
    const a = init.arena.allocator();
    var outbuf: [8192]u8 = undefined;
    var errbuf: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &outbuf);
    var err = std.Io.File.stderr().writerStreaming(init.io, &errbuf);
    var ctx = cli.Ctx{ .io = init.io, .gpa = a, .env = init.environ_map, .out = &out.interface, .err = &err.interface };
    const argv = try init.minimal.args.toSlice(a);
    var front = @import("cmd_cli.zig").Front{ .ctx = &ctx, .env = init.environ_map };
    const words = try front.parse(argv[1..]);
    const cmd = words[0];
    if (!handles(cmd) and !eq(cmd, "merge-tree")) ctx.usage("merge-commands <strategy> <base>... -- <head> <remote> ...");
    var r = ctx.openRepo();
    var s = try ci.initState(&ctx, &r, try std.process.currentPathAlloc(ctx.io, a));
    s.cfg = try @import("cmd_config.zig").read(&ctx, &r);
    if (eq(cmd, "merge-tree")) {
        writeTree(&s, words[1..]) catch |e| switch (e) {
            error.Reported => ctx.exit(128),
            error.Refused => ctx.exit(1),
            else => ctx.die("{s}: {t}", .{ cmd, e }),
        };
        ctx.exit(s.code);
    }
    if (@import("refs.zig").boolean(s.cfg.get("core", "bare"), false) and ctx.env.get("GIT_WORK_TREE") == null) ctx.die("this operation must be run in a work tree", .{});
    run(&s, cmd, words[1..]) catch |e| switch (e) {
        error.Reported => ctx.exit(128),
        error.Refused => ctx.exit(1),
        error.Usage => ctx.exit(129),
        else => ctx.die("{s}: {t}", .{ cmd, e }),
    };
    ctx.exit(s.code);
}

// Keep the general merge-tree parser for trivial merges, explicit bases and
// single-base histories. Only the multi-base case needs a virtual ancestor.
pub fn writeTree(s: *State, args: Args) !void {
    const general = @import("hist2_tree.zig").run;
    var names = args;
    var nul = false;
    var names_only = false;
    var messages: ?bool = null;
    var favor: m.Favor = .normal;
    while (names.len > 2) {
        const arg = names[0];
        names = names[1..];
        if (eq(arg, "--")) break;
        if (eq(arg, "--write-tree") or eq(arg, "--allow-unrelated-histories")) continue;
        if (eq(arg, "--name-only")) {
            names_only = true;
        } else if (eq(arg, "-z")) {
            nul = true;
        } else if (eq(arg, "--messages") or eq(arg, "--no-messages")) {
            messages = eq(arg, "--messages");
        } else if (eq(arg, "--no-strategy-option")) {
            favor = .normal;
        } else {
            const opt = if (eq(arg, "-X") or eq(arg, "--strategy-option")) blk: {
                if (names.len < 3) return general(s, args);
                const value = names[0];
                names = names[1..];
                break :blk value;
            } else if (std.mem.startsWith(u8, arg, "-X")) arg[2..] else if (std.mem.startsWith(u8, arg, "--strategy-option=")) arg[18..] else return general(s, args);
            if (eq(opt, "ours")) favor = .ours else if (eq(opt, "theirs")) favor = .theirs else return general(s, args);
        }
    }
    if (names.len != 2 or std.mem.startsWith(u8, names[0], "-")) return general(s, args);
    const left = base.resolve(s.repo, names[0]) catch return general(s, args);
    const right = base.resolve(s.repo, names[1]) catch return general(s, args);
    const common = try base.bases(s.repo, &.{ left, right }, .normal);
    if (common.len < 2) return general(s, args);
    const orig = try base.virtualBase(s, common);
    var notes: m.Notices = .empty;
    const result = try m.applyTo(s, null, orig.tree, try m.tree(s, left), try m.tree(s, right), .{ names[0], orig.label, names[1] }, favor, &notes);
    const w = s.ctx.out;
    const end: u8 = if (nul) 0 else '\n';
    try w.print("{s}{c}", .{ m.hex(s, result.auto), end });
    var last: Str = "";
    for (s.idx.entries.items) |e| {
        if (e.stage == 0 or (names_only and eq(last, e.path))) continue;
        last = e.path;
        if (!names_only) try w.print("{o:0>6} {s} {d}\t", .{ e.stat.mode, m.hex(s, e.oid), e.stage });
        if (nul) try w.writeAll(e.path) else try ci.quoted(w, e.path, @import("refs.zig").boolean(s.cfg.get("core", "quotepath"), true));
        try w.writeByte(end);
    }
    const conflict = result.paths.len != 0;
    if (messages orelse conflict) {
        try w.writeByte(end);
        for (notes.items) |note| {
            if (nul) try w.print("1\x00{s}\x00{s}\x00", .{ note.path, note.kind });
            try w.writeAll(note.text);
            if (nul) try w.writeByte(0);
        }
    }
    s.code = @intFromBool(conflict);
}
