//! Configured diff/merge commands. Filenames are arguments or environment
//! values, never interpolated in shell source.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;
const Args = []const [:0]const u8;
const Ctx = @import("main.zig").Ctx;
const refs = @import("refs.zig");
const fmt = std.fmt.allocPrint;
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const cwd = std.Io.Dir.cwd;
const ci = @import("cmd_index.zig");
const Temp = @import("sign.zig").Temp;
const path = std.fs.path;
const index = @import("index.zig");
const Batch = @import("merge_store.zig").Batch;
const Oid = @import("object.zig").Oid;

pub const Tool = struct {
    name: Str,
    cmd: Str,
    trust: bool,
    prompt: bool,
    directory: bool = false,
    symlinks: bool = true,
    executable: ?Str = null,
    fn launch(t: Tool, c: *Ctx, root: Str, local: Str, remote: Str, base: Str, merged: Str) !bool {
        if (t.cmd.len == 0) return error.NoTool;
        var env = try c.env.clone(c.gpa);
        try env.put("LOCAL", local);
        try env.put("REMOTE", remote);
        try env.put("BASE", base);
        try env.put("MERGED", merged);
        if (t.executable) |exe| try env.put("ZIGIT_TOOL", exe);
        try c.out.flush();
        try c.err.flush();
        var child = try std.process.spawn(c.io, .{ .argv = &.{ "/bin/sh", "-c", t.cmd, t.name, merged, local, remote }, .environ_map = &env, .cwd = .{ .path = root } });
        defer child.kill(c.io);
        const term = try child.wait(c.io);
        return term == .exited and (term.exited == 0 or (!t.trust and term.exited < 126));
    }
};
fn answer(c: *Ctx) !u8 {
    try c.out.flush();
    var buf: [1]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(c.io, &buf);
    var first: u8 = 0;
    while (reader.interface.takeByte()) |b| {
        if (b == '\n') return first;
        if (first == 0) first = std.ascii.toLower(b);
    } else |e| if (e != error.EndOfStream) return e;
    return if (first == 0) 255 else first;
}
fn tempDir(c: *Ctx) !Str {
    var nonce: [12]u8 = undefined;
    c.io.random(&nonce);
    const dir = try fmt(c.gpa, "{s}/zigit-diff-{s}", .{ mem.trimEnd(u8, c.env.get("TMPDIR") orelse "/tmp", "/"), std.fmt.bytesToHex(nonce, .lower) });
    try cwd().createDir(c.io, dir, if (std.Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir);
    return dir;
}
pub fn diff(t: *const Tool, s: *ci.State, changes: []@import("diff_output.zig").Change) !void {
    const c = s.ctx;
    const dir = try tempDir(c);
    var preserve = false;
    defer if (!preserve) cwd().deleteTree(c.io, dir) catch {};
    const Copy = struct { src: Str, dest: Str, original: Str };
    var copies: std.ArrayList(Copy) = .empty;
    const left = try fmt(c.gpa, "{s}/left/", .{dir});
    const right = try fmt(c.gpa, "{s}/right/", .{dir});
    try cwd().createDir(c.io, left, .default_dir);
    try cwd().createDir(c.io, right, .default_dir);
    for (changes, 1..) |*change, n| {
        var files = [2]Str{ "/dev/null", "/dev/null" };
        for ([_]*@import("diff_output.zig").File{ &change.old, &change.new }, 0..) |f, k| {
            if (f.mode == 0) continue;
            if (!index.validPath(f.path, f.mode)) return error.BadPath;
            if (f.working and !t.directory) {
                files[k] = f.path;
                continue;
            }
            const dest = try path.join(c.gpa, &.{ if (k == 0) left else right, f.path });
            try cwd().createDirPath(c.io, path.dirname(dest).?);
            const bytes = try f.load(s.repo);
            if (t.directory and k == 1 and (f.mode == 0o100644 or f.mode == 0o100755)) {
                const work = try s.workPath(f.path);
                const st = try s.stat(f.path, null);
                if (st != null and (st.?.mode == 0o100644 or st.?.mode == 0o100755)) {
                    const original = try cwd().readFileAlloc(c.io, work, c.gpa, .unlimited);
                    if (eq(original, bytes)) {
                        if (t.symlinks) {
                            try cwd().symLink(c.io, work, dest, .{});
                            continue;
                        }
                        try copies.append(c.gpa, .{ .src = dest, .dest = work, .original = original });
                    }
                }
            }
            try cwd().writeFile(c.io, .{ .sub_path = dest, .data = if (f.mode == 0o120000) try fmt(c.gpa, "{s}\n", .{bytes}) else bytes });
            files[k] = dest;
        }
        if (t.directory) continue;
        const name = change.new.path;
        if (t.prompt) {
            try c.out.print("\nViewing ({d}/{d}): '{s}'\nLaunch '{s}' [Y/n]? ", .{ n, changes.len, name, t.name });
            switch (try answer(c)) {
                'n' => continue,
                255 => return,
                else => {},
            }
        }
        if (!try t.launch(c, s.root, files[0], files[1], name, name)) {
            try c.err.print("fatal: external diff died, stopping at {s}\n", .{name});
            return error.ToolFailed;
        }
    }
    if (t.directory and !try t.launch(c, s.root, left, right, "", "")) return error.ToolFailed;
    for (copies.items) |copy| {
        const next = cwd().readFileAlloc(c.io, copy.src, c.gpa, .unlimited) catch continue;
        if (eq(copy.original, next)) continue;
        preserve = true;
        const current = try cwd().readFileAlloc(c.io, copy.dest, c.gpa, .unlimited);
        if (!eq(copy.original, current)) {
            try c.err.print("warning: both files changed, keeping {s} and {s}\n", .{ copy.dest, copy.src });
            return error.ToolFailed;
        }
        const st = try cwd().statFile(c.io, copy.dest, .{ .follow_symlinks = false });
        if (st.kind != .file) return error.ToolFailed;
        var lock = try index.Lock.acquire(c.io, try fmt(c.gpa, "{s}.lock", .{copy.dest}), copy.dest);
        defer lock.deinit(c.io);
        try lock.file.setPermissions(c.io, st.permissions);
        try lock.commit(c.io, next);
        preserve = false;
    }
}
pub fn tools(c: *Ctx, args: Args, merge: bool) !void {
    const kind: Str = if (merge) "mergetool" else "difftool";
    for (args) |v| {
        if (eq(v, "--tool-help")) {
            try c.out.print("'git {s} --tool=<tool>' may be set to one of the following:\n", .{kind});
            try c.out.writeAll("\t\tvimdiff\n\t\tvimdiff3\n\t\tgvimdiff2\n\t\taraxis\n\t\txxdiff\n\t\tmeld\n");
            const config = try @import("cmd_config.zig").read(c, null);
            for (config.entries.items) |e| if (starts(e.section, kind) and e.section.len > kind.len + 1 and eq(e.key, "cmd")) {
                try c.out.print("\t\t{s}\n", .{e.section[kind.len + 1 ..]});
            };
            return;
        }
        if (eq(v, "-h")) {
            try c.out.print("usage: git {s} [--tool=<tool>] [--no-prompt] [<paths>...]\n", .{kind});
            c.exit(129);
        }
        if (eq(v, "--")) break;
    }
    var r = c.openRepo();
    const cfg = try @import("cmd_config.zig").read(c, &r);
    const group: Str = if (merge) "merge" else "diff";
    var pass: std.ArrayList([:0]const u8) = .empty;
    var name: ?Str = null;
    var ext: ?Str = null;
    var trust: ?bool = null;
    var directory = false;
    var symlinks = true;
    var prompt = refs.boolean(cfg.get(kind, "prompt") orelse cfg.get("mergetool", "prompt"), true);
    if (!merge and c.env.get("GIT_DIFFTOOL_NO_PROMPT") != null) prompt = false;
    if (!merge and c.env.get("GIT_DIFFTOOL_PROMPT") != null) prompt = true;
    const default = cfg.get(kind, "guiDefault") orelse "false";
    var gui = if (eq(default, "auto")) (c.env.get("DISPLAY") orelse @as(Str, "")).len != 0 else refs.boolean(default, false);
    var explicit = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const v = args[i];
        if (eq(v, "--")) {
            try pass.appendSlice(c.gpa, args[i + @as(usize, @intFromBool(merge)) ..]);
            break;
        } else if (eq(v, "-y") or eq(v, "--no-prompt")) prompt = false else if (eq(v, "--prompt")) prompt = true else if (eq(v, "-g") or eq(v, "--gui") or eq(v, "--no-gui")) {
            gui = !eq(v, "--no-gui");
            explicit = gui;
        } else if (eq(v, "-d") or eq(v, "--dir-diff")) directory = true else if (eq(v, "--no-dir-diff")) directory = false else if (eq(v, "--symlinks") or eq(v, "--no-symlinks")) symlinks = eq(v, "--symlinks") else if (eq(v, "--trust-exit-code") or eq(v, "--no-trust-exit-code")) trust = eq(v, "--trust-exit-code") else if (starts(v, "--tool=")) name = v[7..] else if (starts(v, "--extcmd=")) ext = v[9..] else if (eq(v, "--tool") or eq(v, "-t") or eq(v, "--extcmd") or eq(v, "-x")) {
            i += 1;
            if (i == args.len) c.usage(kind);
            if (eq(v, "--tool") or eq(v, "-t")) name = args[i] else ext = args[i];
        } else try pass.append(c.gpa, v);
    }
    if ((explicit and (name != null or ext != null)) or (name != null and ext != null)) c.usage(kind);
    const selected = name orelse (if (merge) null else c.env.get("GIT_DIFF_TOOL")) orelse (if (gui) cfg.get(group, "guitool") orelse cfg.get("merge", "guitool") else null) orelse cfg.get(group, "tool") orelse cfg.get("merge", "tool") orelse "";
    const section = try fmt(c.gpa, "{s}.{s}", .{ kind, selected });
    const fallback = try fmt(c.gpa, "mergetool.{s}", .{selected});
    const builtins = [_]Str{ "vimdiff", "vimdiff3", "gvimdiff2", "araxis", "xxdiff", "meld", "tkdiff" };
    const builtin = for (builtins) |key| {
        if (eq(selected, key)) break true;
    } else false;
    const external_file = if (ext) |cmd| if (cwd().statFile(c.io, cmd, .{})) |st| st.kind == .file else |_| false else false;
    const executable = if (external_file) ext else cfg.get(section, "path") orelse if (builtin) selected else null;
    const command = if (external_file) @as(Str, "\"$ZIGIT_TOOL\" \"$LOCAL\" \"$REMOTE\"") else if (ext) |cmd| try fmt(c.gpa, "{s} \"$LOCAL\" \"$REMOTE\"", .{cmd}) else cfg.get(section, "cmd") orelse cfg.get(fallback, "cmd") orelse if (executable != null) (if (merge) @as(Str, "\"$ZIGIT_TOOL\" \"$LOCAL\" \"$MERGED\" \"$REMOTE\"") else "\"$ZIGIT_TOOL\" \"$LOCAL\" \"$REMOTE\"") else if (selected.len == 0) @as(Str, "") else c.die("Unknown {s} tool '{s}'", .{ group, selected });
    const t = Tool{ .executable = executable, .symlinks = symlinks, .name = ext orelse selected, .cmd = command, .directory = directory, .prompt = prompt, .trust = trust orelse refs.boolean(cfg.get(section, "trustExitCode") orelse cfg.get(kind, "trustExitCode"), merge) };
    if (merge) return mergeIndex(c, pass.items, &t, false);
    try @import("cmd_diff.zig").tool(c, pass.items, &t);
}
const Conflict = struct {
    file: Str,
    ids: [3]?Oid = .{ null, null, null },
    modes: [3]u32 = .{ 0, 0, 0 },
    fn blob(f: Conflict, s: *ci.State, k: usize) !Str {
        const id = f.ids[k] orelse return "";
        const obj = try s.repo.readObject(&id);
        if (obj.kind != .blob) return error.NotBlob;
        return @import("convert.zig").smudge(s, .{ .path = f.file, .stat = .{ .mode = f.modes[k] }, .oid = id }, obj.data);
    }
    fn external(f: Conflict, c: *Ctx, program: Str) !bool {
        var argv = [_]Str{ program, "", "", "", f.file, "", "", "" };
        for (f.ids, 0..) |id, k| if (id) |oid| {
            argv[1 + k] = @import("transport.zig").hex(c, oid);
            argv[5 + k] = try fmt(c.gpa, "{o}", .{f.modes[k]});
        };
        var child = try std.process.spawn(c.io, .{ .argv = &argv, .environ_map = c.env });
        defer child.kill(c.io);
        const term = try child.wait(c.io);
        return term == .exited and term.exited == 0;
    }
    fn resolve(f: Conflict, s: *ci.State, t: ?*const Tool) !bool {
        const c = s.ctx;
        const file = f.file;
        if (!index.validPath(file, 0o100644)) return error.BadPath;
        if (t != null and (f.modes[1] == 0o160000 or f.modes[2] == 0o160000 or f.ids[1] == null or f.ids[2] == null)) {
            var batch = try Batch.begin(s);
            defer batch.deinit();
            try c.out.print("Conflict for '{s}': choose (l)ocal, (r)emote, (d)elete or (c)reated: ", .{file});
            const choice = try answer(c);
            const k: usize = switch (choice) {
                'l' => 1,
                'r' => 2,
                'c', 'm' => if (f.ids[1] != null) 1 else 2,
                'd' => 0,
                else => return false,
            };
            if (k == 0 or f.ids[k] == null) {
                _ = s.idx.remove(file);
                if (try s.stat(file, null)) |st| if (st.mode != 0o040000 and st.mode != 0o160000) try batch.workBytes(file, null, 0, false);
            } else {
                try s.idx.put(c.gpa, .{ .path = file, .oid = f.ids[k].?, .stat = .{ .mode = f.modes[k] } });
                if (f.modes[k] != 0o160000) try batch.workBytes(file, try f.blob(s, k), f.modes[k], true);
            }
            try batch.finish("", &.{});
            return true;
        }
        for (f.modes) |mode| if (mode != 0 and mode != 0o100644 and mode != 0o100755) return error.UnsupportedMode;
        const st = try s.stat(file, null);
        if (st != null and st.?.mode == 0o120000) return error.UnsupportedMode;
        const base = try f.blob(s, 0);
        const local = try f.blob(s, 1);
        const remote = try f.blob(s, 2);
        var b = try Batch.begin(s);
        defer b.deinit();
        const mode = if (f.modes[1] == 0 or f.modes[1] == f.modes[0]) f.modes[2] else f.modes[1];
        var data: ?Str = null;
        var conflict = false;
        if (t) |tool| {
            if (f.ids[1] == null or f.ids[2] == null) return false;
            try c.out.print("Normal merge conflict for '{s}':\n  {{local}}: {s} file\n  {{remote}}: {s} file\n", .{ file, if (f.ids[0] == null) @as(Str, "created") else "modified", if (f.ids[0] == null) @as(Str, "created") else "modified" });
            if (tool.prompt) {
                try c.out.print("Hit return to start merge resolution tool ({s}): ", .{tool.name});
                _ = try answer(c);
            }
            const a = try Temp.init(c, base);
            defer a.close();
            const l = try Temp.init(c, local);
            defer l.close();
            const r = try Temp.init(c, remote);
            defer r.close();
            const dest = try s.workPath(file);
            const old = try cwd().readFileAlloc(c.io, dest, c.gpa, .unlimited);
            if (!try tool.launch(c, s.root, l.name, r.name, a.name, try fmt(c.gpa, "./{s}", .{file}))) return false;
            data = try cwd().readFileAlloc(c.io, dest, c.gpa, .unlimited);
            if (refs.boolean(s.cfg.get("mergetool", "keepBackup"), true)) try b.workBytes(try fmt(c.gpa, "{s}.orig", .{file}), old, mode, false);
        } else {
            if (f.ids[1] == null or f.ids[2] == null) {
                if (f.ids[0] == null) data = if (f.ids[1] == null) remote else local else if (!eq(base, if (f.ids[1] == null) remote else local)) return false;
            } else {
                try c.out.print("Auto-merging {s}\n", .{file});
                const result = try @import("merge_file.zig").merge(c.gpa, local, base, remote, .{ .labels = .{ ".our", ".base", ".their" } });
                data = result.data;
                conflict = result.conflicts != 0 or f.ids[0] == null;
            }
            try b.workBytes(file, data, mode, !conflict and data != null);
        }
        if (!conflict) {
            if (data) |bytes| {
                const clean = try @import("convert.zig").clean(s, file, mode, bytes, .inspect);
                try s.idx.put(c.gpa, .{ .path = file, .stat = .{ .mode = mode }, .oid = try s.repo.writeObject(.blob, clean) });
            } else _ = s.idx.remove(file);
        }
        try b.finish("", &.{});
        if (conflict) try c.err.print("ERROR: content conflict in {s}\n", .{file});
        return !conflict;
    }
};
pub fn mergeIndex(c: *Ctx, args: Args, t: ?*const Tool, one: bool) !void {
    var repo = c.openRepo();
    const here = try std.process.currentPathAlloc(c.io, c.gpa);
    var s = try ci.initState(c, &repo, here);
    s.cfg = try @import("cmd_config.zig").read(c, &repo);
    if (c.env.get("GIT_WORK_TREE") == null) if (s.cfg.get("core", "worktree")) |root| {
        s.root = try path.resolve(c.gpa, &.{ repo.path, root });
        s.prefix = "";
    };
    var quiet = false;
    var keep = false;
    var program: Str = "git-merge-one-file";
    var list: std.ArrayList(Conflict) = .empty;
    var i: usize = 0;
    if (one) {
        if (args.len != 7) c.usage("git merge-one-file <base> <ours> <theirs> <path> <modes>...");
        var f = Conflict{ .file = args[3] };
        for (0..3) |k| if (args[k].len > 0) {
            f.ids[k] = try Oid.parseHex(repo.algo, args[k]);
            f.modes[k] = try std.fmt.parseInt(u32, args[k + 4], 8);
        };
        try list.append(c.gpa, f);
    } else {
        if (t == null) {
            while (i < args.len) : (i += 1) {
                if (eq(args[i], "-o")) keep = true else if (eq(args[i], "-q")) quiet = true else break;
            }
            if (i >= args.len or args.len - i < 2) c.usage("git merge-index [-o] [-q] <program> (-a | <paths>...)");
            program = args[i];
            i += 1;
            if (eq(args[i], "--")) i += 1;
        }
        const file = c.env.get("GIT_INDEX_FILE") orelse try path.join(c.gpa, &.{ repo.path, "index" });
        const idx = try index.Index.decode(c.gpa, repo.algo, try cwd().readFileAlloc(c.io, file, c.gpa, .unlimited), c.err);
        for (idx.entries.items) |entry| {
            if (entry.stage == 0) continue;
            if (i < args.len and !eq(args[i], "-a")) {
                for (args[i..]) |arg| {
                    const p = try s.normalize(arg);
                    if (eq(p, entry.path) or (starts(entry.path, p) and entry.path[p.len] == '/')) break;
                } else continue;
            }
            if (list.items.len == 0 or !eq(list.items[list.items.len - 1].file, entry.path)) try list.append(c.gpa, .{ .file = entry.path });
            const last = &list.items[list.items.len - 1];
            last.ids[entry.stage - 1] = entry.oid;
            last.modes[entry.stage - 1] = entry.stat.mode;
        }
    }
    if (t != null) {
        if (list.items.len == 0) return c.out.writeAll("No files need merging\n");
        try c.out.writeAll("Merging:\n");
        for (list.items) |f| try c.out.print("{s}\n", .{f.file});
        try c.out.writeByte('\n');
    }
    const builtin = eq(program, "git-merge-one-file");
    if (builtin and refs.boolean(s.cfg.get("core", "bare"), false) and c.env.get("GIT_WORK_TREE") == null) c.die("this operation must be run in a work tree", .{});
    var failed = false;
    for (list.items) |f| {
        const ok = if (builtin) try f.resolve(&s, t) else try f.external(c, program);
        if (!ok) {
            failed = true;
            if (!keep) break;
        }
    }
    if (failed) {
        if (!quiet and !one and t == null) c.die("merge program failed", .{});
        c.exit(1);
    }
}
