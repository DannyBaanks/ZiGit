//! Build a commit from the locked index and publish it through refs.Transaction.
const std = @import("std");
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const refs = @import("refs.zig");
const commit = @import("commit.zig");
const ident = @import("commit_ident.zig");
const log = @import("log.zig");
const dates = @import("log_date.zig");
const object = @import("object.zig");
const Oid = object.Oid;
const Repo = @import("repo.zig").Repo;
const index = @import("index.zig");
const staging = @import("cmd_index.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const fmt = std.fmt.allocPrint;
const cwd = std.Io.Dir.cwd;
const usage = "git commit [<options>] [-m <msg> | -F <file>]";
const Cleanup = enum { strip, whitespace, verbatim };

fn eq(x: Str, y: Str) bool {
    return mem.eql(u8, x, y);
}
fn starts(x: Str, p: Str) bool {
    return mem.startsWith(u8, x, p);
}

const Options = struct {
    all: bool = false,
    amend: bool = false,
    quiet: bool = false,
    key: ?Str = null,
    verify: bool = true,
    rewrite: bool = true,
    no_gpg: bool = false,
    sign: bool = false,
    allow_empty: bool = false,
    allow_empty_message: bool = false,
    no_edit: bool = false,
    author: ?Str = null,
    date: ?Str = null,
    cleanup: ?Str = null,
    file: ?Str = null,
    messages: std.ArrayList(Str) = .empty,

    fn parse(ctx: *Ctx, args: Args) !Options {
        var o = Options{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eq(arg, "--all")) {
                o.all = true;
            } else if (eq(arg, "--amend")) {
                o.amend = true;
            } else if (eq(arg, "--no-edit")) {
                o.no_edit = true;
            } else if (eq(arg, "--allow-empty")) {
                o.allow_empty = true;
            } else if (eq(arg, "--allow-empty-message")) {
                o.allow_empty_message = true;
            } else if (eq(arg, "--quiet")) {
                o.quiet = true;
            } else if (eq(arg, "--no-gpg-sign")) {
                o.no_gpg = true;
            } else if (eq(arg, "--gpg-sign") or starts(arg, "--gpg-sign=")) {
                o.key = if (arg.len > 10) arg[11..] else "";
                o.no_gpg = false;
            } else if (eq(arg, "--signoff")) {
                o.sign = true;
            } else if (eq(arg, "--no-post-rewrite")) {
                o.rewrite = false;
            } else if (eq(arg, "--no-verify") or eq(arg, "--verify")) {
                o.verify = eq(arg, "--verify");
            } else if (eq(arg, "--") and i + 1 == args.len) {
                break;
            } else if (starts(arg, "--")) {
                const n = mem.indexOfScalar(u8, arg, '=') orelse arg.len;
                const opt = arg[0..n];
                const val = if (n < arg.len) arg[n + 1 ..] else blk: {
                    i += 1;
                    if (i >= args.len) ctx.usage(usage);
                    break :blk args[i];
                };
                if (eq(opt, "--author")) {
                    o.author = val;
                } else if (eq(opt, "--date")) {
                    o.date = val;
                } else if (eq(opt, "--file")) {
                    o.file = val;
                } else if (eq(opt, "--cleanup")) {
                    o.cleanup = val;
                } else if (eq(opt, "--message")) {
                    try o.messages.append(ctx.gpa, val);
                } else ctx.usage(usage);
            } else if (arg.len >= 2 and arg[0] == '-') {
                for (arg[1..], 2..) |ch, pos| switch (ch) {
                    'a' => o.all = true,
                    'q' => o.quiet = true,
                    'n' => o.verify = false,
                    'S' => {
                        o.key = arg[pos..];
                        o.no_gpg = false;
                        break;
                    },
                    's' => o.sign = true,
                    'm', 'F' => {
                        const val = if (pos < arg.len) arg[pos..] else blk: {
                            i += 1;
                            if (i >= args.len) ctx.usage(usage);
                            break :blk args[i];
                        };
                        if (ch == 'm') try o.messages.append(ctx.gpa, val) else o.file = val;
                        break;
                    },
                    else => ctx.usage(usage),
                };
            } else ctx.usage(usage);
        }
        if (o.file != null and o.messages.items.len != 0) ctx.die("options '-m' and '-F' cannot be used together", .{});
        return o;
    }

    fn message(o: Options, ctx: *Ctx, old: Str) !Str {
        if (o.file) |f| {
            if (eq(f, "-")) {
                var buf: [4096]u8 = undefined;
                var reader = std.Io.File.stdin().readerStreaming(ctx.io, &buf);
                return reader.interface.allocRemaining(ctx.gpa, .unlimited);
            }
            return cwd().readFileAlloc(ctx.io, f, ctx.gpa, .unlimited) catch |err| {
                try ctx.err.print("fatal: could not read log file '{s}': {s}\n", .{ f, if (err == error.FileNotFound) "No such file or directory" else @errorName(err) });
                return error.Reported;
            };
        }
        if (o.messages.items.len == 0) return old;
        var out: std.Io.Writer.Allocating = .init(ctx.gpa);
        for (o.messages.items, 0..) |m, i| {
            if (i != 0) try out.writer.writeByte('\n');
            try out.writer.writeAll(m);
            if (m.len != 0 and m[m.len - 1] != '\n') try out.writer.writeByte('\n');
        }
        return out.written();
    }
};

pub fn cleanup(a: mem.Allocator, raw: Str, mode: Cleanup, comment: u8) !Str {
    if (mode == .verbatim) return raw;
    var lines = mem.splitScalar(u8, raw, '\n');
    var out: std.Io.Writer.Allocating = .init(a);
    var blank = false;
    while (lines.next()) |line| {
        if (mode == .strip and line.len != 0 and line[0] == comment) continue;
        const text = mem.trimEnd(u8, line, " \r\t\x0b\x0c");
        if (text.len == 0) {
            blank = out.written().len != 0;
            continue;
        }
        if (blank) try out.writer.writeByte('\n');
        blank = false;
        try out.writer.print("{s}\n", .{text});
    }
    return out.written();
}

pub fn signoff(a: mem.Allocator, raw: Str, id: commit.Ident) !Str {
    const trailer = try fmt(a, "Signed-off-by: {s} <{s}>\n", .{ id.name, id.email });
    if (mem.endsWith(u8, raw, trailer)) return raw;
    const last = if (mem.lastIndexOf(u8, raw, "\n\n")) |off| raw[off + 2 ..] else "";
    var lines = mem.tokenizeScalar(u8, last, '\n');
    var trailers = false;
    while (lines.next()) |line| {
        const pos = mem.indexOfScalar(u8, line, ':') orelse {
            trailers = false;
            break;
        };
        if (mem.indexOfScalar(u8, line[0..pos], ' ') != null) {
            trailers = false;
            break;
        }
        trailers = true;
    }
    return mem.concat(a, u8, &.{ raw, if (mem.endsWith(u8, raw, "\n")) "" else "\n", if (trailers) "" else "\n", trailer });
}

fn detached(s: *staging.State, head: Oid) !void {
    const r = s.repo;
    const data = r.dir.readFileAlloc(r.io, "logs/HEAD", r.gpa, .unlimited) catch "";
    var store = refs.Store{ .repo = r };
    var lines = mem.splitBackwardsScalar(u8, data, '\n');
    const width = r.algo.hexLen();
    while (lines.next()) |line| {
        if (line.len < width * 2 + 2 or mem.indexOf(u8, line, "\tcheckout: moving from ") == null) continue;
        const to = mem.lastIndexOf(u8, line, " to ") orelse continue;
        const start = Oid.parseHex(r.algo, line[width + 1 ..][0..width]) catch continue;
        var buf: [64]u8 = undefined;
        var label = refs.abbrev(r, start, 7, &buf);
        if (store.lookup(line[to + 4 ..])) |match| {
            if (match.oid.eql(start) and starts(match.name, "refs/")) label = if (starts(match.name, "refs/tags/")) match.name[10..] else match.name;
        }
        return s.ctx.out.print("HEAD detached {s} {s}\n", .{ if (start.eql(head)) @as(Str, "at") else "from", label });
    }
    try s.ctx.out.writeAll("Not currently on any branch.\n");
}

fn nothing(s: *staging.State, head: refs.Ref, branch: Str, initial: bool, amend: bool) !u8 {
    const w = s.ctx.out;
    if (eq(head.name, "HEAD") and head.value.oid != null) try detached(s, head.value.oid.?) else try w.print("On branch {s}\n", .{branch});
    if (initial) try w.writeAll("\nInitial commit\n\n");
    var changed: std.ArrayList(Str) = .empty;
    var deleted = false;
    for (s.idx.entries.items) |*entry| {
        if (entry.flags & (index.skip | index.assume) != 0) continue;
        const st = try s.stat(entry.path, entry);
        if (!try s.changed(entry.*, st)) continue;
        if (st == null) deleted = true;
        try changed.append(s.ctx.gpa, try fmt(s.ctx.gpa, "\t{s}{s}\n", .{ if (st == null) @as(Str, "deleted:    ") else "modified:   ", entry.path }));
    }
    if (changed.items.len != 0) {
        try w.print("Changes not staged for commit:\n  (use \"git add{s} <file>...\" to update what will be committed)\n  (use \"git restore <file>...\" to discard changes in working directory)\n", .{if (deleted) @as(Str, "/rm") else ""});
        for (changed.items) |line| try w.writeAll(line);
        try w.writeByte('\n');
    }
    var names: std.ArrayList(Str) = .empty;
    try staging.others(s, .{}, "", &names);
    if (names.items.len != 0) {
        try w.writeAll("Untracked files:\n  (use \"git add <file>...\" to include in what will be committed)\n");
        mem.sort(Str, names.items, {}, struct {
            fn less(_: void, x: Str, y: Str) bool {
                return mem.lessThan(u8, x, y);
            }
        }.less);
        for (names.items) |p| try w.print("\t{s}\n", .{p});
        try w.writeByte('\n');
    }
    if (amend) {
        try w.writeAll("No changes\n");
        try s.ctx.err.writeAll("You asked to amend the most recent commit, but doing so would make\nit empty. You can repeat your command with --allow-empty, or you can\nremove the commit entirely with \"git reset HEAD^\".\n");
    } else if (changed.items.len != 0) {
        try w.writeAll("no changes added to commit (use \"git add\" and/or \"git commit -a\")\n");
    } else if (names.items.len != 0) {
        try w.writeAll("nothing added to commit but untracked files present (use \"git add\" to track)\n");
    } else if (initial) {
        try w.writeAll("nothing to commit (create/copy files and use \"git add\" to track)\n");
    } else try w.writeAll("nothing to commit, working tree clean\n");
    return 1;
}

pub fn run(ctx: *Ctx, args: Args) void {
    var repo = ctx.openRepo();
    const code = execute(ctx, &repo, args) catch |e| switch (e) {
        error.Reported => ctx.exit(128),
        error.Corrupt => ctx.die("index file corrupt", .{}),
        else => ctx.die("commit: {t}", .{e}),
    };
    ctx.exit(code);
}

fn execute(ctx: *Ctx, r: *Repo, args: Args) !u8 {
    const a = ctx.gpa;
    const cfg = try @import("cmd_config.zig").read(ctx, r);
    if (refs.boolean(cfg.get("core", "bare"), false) and ctx.env.get("GIT_WORK_TREE") == null) ctx.die("this operation must be run in a work tree", .{});
    const o = try Options.parse(ctx, args);
    var store = refs.Store{ .repo = r };
    const head = try store.follow("HEAD");
    const old = head.value.oid;
    const branch: Str = if (starts(head.name, "refs/heads/")) head.name[11..] else "detached HEAD";
    if (o.amend and old == null) ctx.die("You have nothing to amend.", .{});
    const prev = if (old) |oid| try log.Record.read(r, oid) else null;
    const author_override = if (o.author) |who| ident.lookup(ctx, &store, who) catch ctx.die("--author '{s}' is not 'Name <email>' and matches no existing author", .{who}) else if (o.amend) prev.?.author else null;
    const mode_text = o.cleanup orelse cfg.get("commit", "cleanup") orelse "default";
    const mode: Cleanup = if (eq(mode_text, "default")) .whitespace else std.meta.stringToEnum(Cleanup, mode_text) orelse ctx.die("Invalid cleanup mode {s}", .{mode_text});
    const comment = cfg.get("core", "commentChar") orelse "#";
    const cc = if (comment.len == 1) comment[0] else '#';
    const here = try std.process.currentPathAlloc(ctx.io, a);
    const root = if (ctx.env.get("GIT_WORK_TREE")) |p| try std.fs.path.resolve(a, &.{ here, p }) else r.gitfile_root orelse if (eq(std.fs.path.basename(r.path), ".git")) std.fs.path.dirname(r.path).? else here;
    var s = staging.State{ .ctx = ctx, .repo = r, .cfg = cfg, .root = root, .prefix = "" };
    const path = if (ctx.env.get("GIT_INDEX_FILE")) |p| try std.fs.path.resolve(a, &.{ here, p }) else try std.fs.path.join(a, &.{ r.path, "index" });
    const lp = try fmt(a, "{s}.lock", .{path});
    var lock = index.Lock.acquire(ctx.io, lp, path) catch |e| switch (e) {
        error.PathAlreadyExists => return staging.lockFailed(&s, lp),
        else => return e,
    };
    defer lock.deinit(ctx.io);
    const bytes = cwd().readFileAlloc(ctx.io, path, a, .unlimited) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
    if (bytes) |raw| s.idx = try index.Index.decode(a, r.algo, raw, ctx.err);
    if (s.idx.version == 0) s.idx.version = try s.initialVersion();
    const other = try @import("merge2.zig").secondParent(&s);
    if (other != null and (o.amend or old == null)) return error.MergeInProgress;
    var unmerged: ?Str = null;
    for (s.idx.entries.items) |entry| {
        if (o.all or entry.stage == 0 or eq(entry.path, unmerged orelse "")) continue;
        try ctx.out.print("U\t{s}\n", .{entry.path});
        unmerged = entry.path;
    }
    if (unmerged != null) {
        try ctx.err.writeAll("error: Committing is not possible because you have unmerged files.\nhint: Fix them up in the work tree, and then use 'git add/rm <file>'\nhint: as appropriate to mark resolution and make a commit.\nfatal: Exiting because of an unresolved conflict.\n");
        return error.Reported;
    }
    if (o.all) {
        // Mutating the index may invalidate the entry array. Retain just paths.
        var paths: std.ArrayList(Str) = .empty;
        for (s.idx.entries.items) |*e| {
            if (e.flags & (index.skip | index.assume) != 0 or e.stat.mode == 0o160000) continue;
            if (paths.items.len > 0 and eq(paths.items[paths.items.len - 1], e.path)) continue;
            if (e.stage != 0 or try s.changed(e.*, try s.stat(e.path, e))) try paths.append(a, e.path);
        }
        for (paths.items) |p| try staging.processPath(&s, .{ .remove = true }, p);
    }
    const hooks = @import("sign_hooks.zig");
    const pre = o.verify and try hooks.exists(&s, "pre-commit");
    const can_abort = pre or try hooks.exists(&s, "prepare-commit-msg") or (o.verify and try hooks.exists(&s, "commit-msg"));
    var tree = try staging.writeTree(&s, &.{});
    // An ordinary commit refreshes the real index before checking identity
    // and message errors. Hooks and -a need a rollback-capable private index.
    const pending = can_abort or (o.all and (s.dirty or bytes == null));
    if (pending or s.dirty or bytes == null) {
        // A fresh index timestamp would make a formerly racy entry appear
        // clean to Git. Mark a same-size unstaged change for rechecking.
        if (!o.all and bytes != null) {
            const old_stat = try cwd().statFile(ctx.io, path, .{});
            const seconds = @divFloor(old_stat.mtime.nanoseconds, std.time.ns_per_s);
            for (s.idx.entries.items) |*entry| {
                if (entry.stat.mtime < seconds or entry.stat.size == 0 or
                    entry.flags & (index.assume | index.skip) != 0) continue;
                const st = s.stat(entry.path, entry) catch continue;
                const current = st orelse continue;
                if (current.size == entry.stat.size and current.mtime == entry.stat.mtime and
                    (s.changed(entry.*, current) catch false)) entry.stat.size = 0;
            }
        }
        const encoded = try s.idx.encode(a, r.algo);
        if (pending) try lock.file.writeStreamingAll(ctx.io, encoded) else try lock.commit(ctx.io, encoded);
    }
    const author = try ident.resolve(ctx, &cfg, "AUTHOR", author_override, o.date orelse if (o.amend) prev.?.author.date else null);
    const interactive = o.messages.items.len == 0 and o.file == null and !o.no_edit;
    const hook_opts = hooks.Options{ .index = if (pending) lp else path, .author = author.ident, .no_edit = !interactive };
    if (pre) {
        if (try hooks.run(&s, "pre-commit", &.{}, hook_opts) != 0) return 1;
        s.idx = try index.Index.decode(a, r.algo, try cwd().readFileAlloc(ctx.io, lp, a, .unlimited), ctx.err);
        tree = try staging.writeTree(&s, &.{});
    }
    const signing = if (o.sign) try ident.resolve(ctx, &cfg, "COMMITTER", null, null) else null;
    const raw = try o.message(ctx, if (o.amend) prev.?.message else "");
    const prepared = try cleanup(a, raw, if (mode == .verbatim) .verbatim else .whitespace, cc);
    const edited = if (signing) |id| try signoff(a, prepared, id.ident) else prepared;
    const file = try std.fs.path.join(a, &.{ r.path, "COMMIT_EDITMSG" });
    var msglock = try index.Lock.acquire(ctx.io, try fmt(a, "{s}.lock", .{file}), file);
    defer msglock.deinit(ctx.io);
    try msglock.commit(ctx.io, edited);
    const parents: []const Oid = if (o.amend) prev.?.parents else if (other) |side| &.{ old.?, side } else if (old) |oid| &.{oid} else &.{};
    if (!o.allow_empty and parents.len <= 1) {
        const base = if (parents.len == 0) object.hash(r.algo, .tree, "") else if (o.amend) (try log.Record.read(r, parents[0])).tree else prev.?.tree;
        if (base.eql(tree)) return nothing(&s, head, branch, parents.len == 0, o.amend);
    }
    const hook_file = if (eq(std.fs.path.basename(r.path), ".git")) @as(Str, ".git/COMMIT_EDITMSG") else file;
    const source: []const Str = if (o.file != null or o.messages.items.len != 0) &.{ hook_file, "message" } else if (o.amend) &.{ hook_file, "commit", "HEAD" } else if (other != null) &.{ hook_file, "merge" } else &.{hook_file};
    if (try hooks.run(&s, "prepare-commit-msg", source, hook_opts) != 0) return 1;
    if (interactive and !try hooks.edit(&s, file)) {
        try ctx.err.writeAll("error: There was a problem with the editor 'false'.\nPlease supply the message using either -m or -F option.\n");
        return 1;
    }
    if (o.verify and try hooks.run(&s, "commit-msg", &.{hook_file}, hook_opts) != 0) return 1;
    const message = try cleanup(a, try cwd().readFileAlloc(ctx.io, file, a, .unlimited), mode, cc);
    var lines = mem.tokenizeScalar(u8, message, '\n');
    const empty = if (mode == .verbatim) message.len == 0 else while (lines.next()) |line| {
        if (!starts(line, "Signed-off-by:")) break false;
    } else true;
    if (!o.allow_empty_message and empty) {
        try ctx.err.writeAll("Aborting commit due to empty commit message.\n");
        return 1;
    }
    const committer = signing orelse try ident.resolve(ctx, &cfg, "COMMITTER", null, null);
    const data = try commit.build(a, tree, parents, author.ident, committer.ident, message);
    const id = try r.writeObject(.commit, if (o.no_gpg) data else try @import("sign.zig").sign(ctx, r, &cfg, data, committer.ident, o.key, false));
    const action: Str = if (o.amend) "commit (amend)" else if (old == null) "commit (initial)" else if (other != null) "commit (merge)" else "commit";
    const first = message[0 .. mem.indexOfScalar(u8, message, '\n') orelse message.len];
    var tx = refs.Transaction{ .hook = .{ .ctx = ctx }, .store = store, .cfg = &cfg, .ident = committer.ident, .msg = try fmt(a, "{s}: {s}", .{ action, first }) };
    defer tx.deinit();
    tx.prepare(&.{.{ .name = "HEAD", .old = old orelse Oid{ .algo = r.algo }, .new = id }}) catch |e| {
        if (tx.detail.len == 0) return e;
        try ctx.err.print("fatal: {s}\n", .{tx.detail});
        return error.Reported;
    };
    try tx.commit();
    if (pending) try lock.commit(ctx.io, "");
    try @import("merge2.zig").afterCommit(&s, other != null);
    _ = try hooks.run(&s, "post-commit", &.{}, .{ .index = path, .author = author.ident, .no_edit = !interactive });
    if (o.amend and o.rewrite) {
        const hex = @import("merge.zig").hex;
        _ = try hooks.run(&s, "post-rewrite", &.{"amend"}, .{ .data = try fmt(a, "{s} {s}\n", .{ hex(&s, old.?), hex(&s, id) }) });
    }
    if (!o.quiet) {
        var buf: [64]u8 = undefined;
        const msg = try log.Message.parse(a, message);
        try ctx.out.print("[{s}{s} {s}] {s}\n", .{ branch, if (parents.len == 0) @as(Str, " (root-commit)") else "", refs.abbrev(r, id, 7, &buf), msg.subject });
        if (!eq(author.ident.name, committer.ident.name) or !eq(author.ident.email, committer.ident.email)) try ctx.out.print(" Author: {s} <{s}>\n", .{ author.ident.name, author.ident.email });
        if (o.date != null or o.amend) try ctx.out.print(" Date: {s}\n", .{try dates.format(ctx, author.ident.date, .default)});
        if (!committer.email_given) {
            try ctx.out.print(" Committer: {s} <{s}>\n", .{ committer.ident.name, committer.ident.email });
            if (refs.boolean(cfg.get("advice", "implicitIdentity"), true)) {
                // git's implicit_ident_advice: ~/.gitconfig or the XDG config file
                // exists (GIT_CONFIG_GLOBAL is not consulted).
                const home = ctx.env.get("HOME") orelse "";
                const xdg = ctx.env.get("XDG_CONFIG_HOME");
                const candidates = [_]Str{
                    try std.fs.path.join(a, &.{ home, ".gitconfig" }),
                    if (xdg != null and xdg.?.len != 0) try std.fs.path.join(a, &.{ xdg.?, "git", "config" }) else try std.fs.path.join(a, &.{ home, ".config", "git", "config" }),
                };
                var has_config = false;
                for (candidates) |p| {
                    std.Io.Dir.cwd().access(ctx.io, p, .{}) catch continue;
                    has_config = true;
                }
                if (has_config) {
                    try ctx.out.writeAll("Your name and email address were configured automatically based\non your username and hostname. Please check that they are accurate.\nYou can suppress this message by setting them explicitly:\n\n    git config --global user.name \"Your Name\"\n    git config --global user.email you@example.com\n\nAfter doing this, you may fix the identity used for this commit with:\n\n    git commit --amend --reset-author\n\n");
                } else {
                    try ctx.out.writeAll("Your name and email address were configured automatically based\non your username and hostname. Please check that they are accurate.\nYou can suppress this message by setting them explicitly. Run the\nfollowing command and follow the instructions in your editor to edit\nyour configuration file:\n\n    git config --global --edit\n\nAfter doing this, you may fix the identity used for this commit with:\n\n    git commit --amend --reset-author\n\n");
                }
            }
        }
    }
    return 0;
}
