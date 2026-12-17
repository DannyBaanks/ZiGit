const std = @import("std");
const mem = std.mem;
const refs = @import("refs.zig");
const Repo = @import("repo.zig").Repo;
const Ctx = @import("main.zig").Ctx;
const Config = @import("config.zig").Config;
const Editor = @import("remote_config.zig").Editor;
const Regex = @import("config_regex.zig").Regex;
const t = @import("transport.zig");
const fmt = t.fmt;
const eq = t.eq;
const starts = t.starts;
const Str = []const u8;
const Word = [:0]const u8;
const Args = []const Word;
const List = std.ArrayList(Str);
const Updates = std.ArrayList(refs.Update);
const usage = "git remote [-v | --verbose] [<subcommand>]";
fn less(_: void, a: Str, b: Str) bool {
    return mem.lessThan(u8, a, b);
}
fn err(c: *Ctx, code: u8, comptime f: Str, args: anytype) noreturn {
    c.err.print("error: " ++ f ++ "\n", args) catch {};
    c.exit(code);
}
fn exists(cfg: Config, name: Str) bool {
    for (cfg.entries.items) |e| if (starts(e.section, "remote.") and eq(e.section[7..], name)) return true;
    return false;
}
fn validate(c: *Ctx, cfg: Config, name: Str) void {
    if (exists(cfg, name) and (cfg.get(fmt(c, "remote.{s}", .{name}), "url") != null or cfg.get(fmt(c, "remote.{s}", .{name}), "vcs") != null)) err(c, 3, "remote {s} already exists.", .{name});
    if (!refs.valid(fmt(c, "refs/remotes/{s}/HEAD", .{name}), false, false)) c.die("'{s}' is not a valid remote name", .{name});
}
fn values(c: *Ctx, cfg: Config, sec: Str, key: Str) ![]Str {
    var list: List = .empty;
    for (cfg.entries.items) |e| if (eq(e.section, sec) and std.ascii.eqlIgnoreCase(e.key, key)) try list.append(c.gpa, e.value);
    return list.items;
}
fn listRemotes(c: *Ctx, cfg: Config, verbose: bool) !void {
    var names: List = .empty;
    outer: for (cfg.entries.items) |e| {
        if (!starts(e.section, "remote.")) continue;
        for (names.items) |n| if (eq(n, e.section[7..])) continue :outer;
        try names.append(c.gpa, e.section[7..]);
    }
    mem.sort(Str, names.items, {}, less);
    for (names.items) |n| {
        if (!verbose) {
            try c.out.print("{s}\n", .{n});
            continue;
        }
        const sec = fmt(c, "remote.{s}", .{n});
        const urls = try values(c, cfg, sec, "url");
        const push = try values(c, cfg, sec, "pushurl");
        if (urls.len == 0) {
            try c.out.print("{s}\t\n", .{n});
            continue;
        }
        try c.out.print("{s}\t{s} (fetch)\n", .{ n, urls[0] });
        for (if (push.len > 0) push else urls) |v| try c.out.print("{s}\t{s} (push)\n", .{ n, v });
    }
}
fn writeRefs(c: *Ctx, r: *Repo, updates: []const refs.Update) !void {
    if (updates.len == 0) return;
    var tx = try @import("cmd_refs.zig").transaction(c, r, "remote set-head", false);
    defer tx.deinit();
    try tx.prepare(updates);
    try tx.commitAtomic();
}
fn setHead(c: *Ctx, r: *Repo, n: Str, branch: ?Str) !void {
    const head = fmt(c, "refs/remotes/{s}/HEAD", .{n});
    if (branch) |b| {
        const target = fmt(c, "refs/remotes/{s}/{s}", .{ n, b });
        if (!refs.valid(target, false, false)) return error.InvalidBranch;
        try writeRefs(c, r, &.{.{ .name = head, .target = target, .no_deref = true }});
    } else try writeRefs(c, r, &.{.{ .name = head, .new = .{ .algo = r.algo }, .no_deref = true }});
}
fn spec(c: *Ctx, n: Str, b: Str, mirror: bool) Str {
    return if (mirror) fmt(c, "+refs/{s}:refs/{s}", .{ b, b }) else fmt(c, "+refs/heads/{s}:refs/remotes/{s}/{s}", .{ b, n, b });
}
fn add(c: *Ctx, r: *Repo, cfg: Config, args: Args) !void {
    var branches: List = .empty;
    var pos: List = .empty;
    var master: ?Str = null;
    var tags: ?Str = null;
    var fetch = false;
    var mirror = false;
    var push = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const o = args[i];
        if (eq(o, "-t") or eq(o, "--track") or eq(o, "-m") or eq(o, "--master")) {
            i += 1;
            if (i >= args.len) c.usage(usage);
            if (eq(o, "-t") or eq(o, "--track")) try branches.append(c.gpa, args[i]) else master = args[i];
        } else if (eq(o, "-f") or eq(o, "--fetch")) fetch = true else if (eq(o, "--tags") or eq(o, "--no-tags")) tags = o else if (eq(o, "--mirror=fetch")) mirror = true else if (eq(o, "--mirror=push")) push = true else if (eq(o, "--mirror")) {
            try c.err.writeAll("warning: --mirror is dangerous and deprecated; please\n\t use --mirror=fetch or --mirror=push instead\n");
            mirror = true;
            push = true;
        } else if (starts(o, "-")) c.usage(usage) else try pos.append(c.gpa, o);
    }
    if (pos.items.len != 2) c.usage(usage);
    const name = pos.items[0];
    validate(c, cfg, name);
    if ((mirror or push) and master != null) c.die("specifying a master branch makes no sense with --mirror", .{});
    if (push and !mirror and branches.items.len != 0) c.die("specifying branches to track makes sense only with fetch mirrors", .{});
    var e = try Editor.init(c, r);
    try e.set(fmt(c, "remote.{s}.url", .{name}), pos.items[1]);
    if (branches.items.len == 0 and (!push or mirror)) try branches.append(c.gpa, "*");
    for (branches.items) |b| try e.change(fmt(c, "remote.{s}.fetch", .{name}), spec(c, name, b, mirror), true, .{});
    if (push) try e.set(fmt(c, "remote.{s}.mirror", .{name}), "true");
    if (tags) |v| try e.set(fmt(c, "remote.{s}.tagOpt", .{name}), v);
    e.publish() catch |failure| {
        if (failure != error.PathAlreadyExists) return failure;
        const here = try std.process.currentPathAlloc(c.io, c.gpa);
        const file = try std.fs.path.relative(c.gpa, here, c.env, here, e.file);
        try c.err.print("error: could not lock config file {s}: File exists\n", .{file});
        c.die("could not set 'remote.{s}.url' to '{s}'", .{ name, pos.items[1] });
    };
    if (fetch) {
        try c.out.print("Updating {s}\n", .{name});
        try c.out.flush();
        const rem = try c.gpa.dupeZ(u8, name);
        @import("cmd_transport.zig").run(c, "fetch", if (tags) |flag| &.{ try c.gpa.dupeZ(u8, flag), rem } else &.{rem});
    }
    if (master) |b| try setHead(c, r, name, b);
}
fn urlCommand(c: *Ctx, r: *Repo, cfg: Config, args: Args, get: bool) !void {
    var push = false;
    var all = false;
    var append = false;
    var del = false;
    var pos: List = .empty;
    for (args) |o| {
        if (eq(o, "--push")) push = true else if (get and eq(o, "--all")) all = true else if (!get and eq(o, "--add")) append = true else if (!get and eq(o, "--delete")) del = true else if (starts(o, "-")) c.usage(usage) else try pos.append(c.gpa, o);
    }
    const p = pos.items;
    if (if (get) p.len != 1 else p.len < 2 or p.len > 3 or (append and del) or ((append or del) and p.len > 2)) c.usage(usage);
    if (!exists(cfg, p[0])) err(c, 2, "No such remote '{s}'", .{p[0]});
    const sec = fmt(c, "remote.{s}", .{p[0]});
    const key: Str = if (push) "pushurl" else "url";
    var items = try values(c, cfg, sec, key);
    if (get) {
        if (push and items.len == 0) items = try values(c, cfg, sec, "url");
        if (items.len == 0) c.die("no URLs configured for remote '{s}'", .{p[0]});
        for (items) |v| {
            try c.out.print("{s}\n", .{v});
            if (!all) break;
        }
        return;
    }
    const k = fmt(c, "{s}.{s}", .{ sec, key });
    var e = try Editor.init(c, r);
    if (del or p.len == 3) {
        const pat = p[p.len - 1];
        const regex = Regex.compile(c.gpa, pat) catch c.die("Invalid old URL pattern: {s}", .{pat});
        var hits: usize = 0;
        for (items) |v| if (regex.matches(v)) {
            hits += 1;
        };
        if (del and !push and hits == items.len) c.die("Will not delete all non-push URLs", .{});
        if (hits == 0) {
            if (del) c.die("could not unset '{s}'", .{k});
            c.die("No such URL found: {s}", .{pat});
        }
        try e.change(k, if (del) null else p[1], false, .{ .re = regex });
    } else {
        if (!append and items.len > 1) {
            try c.err.print("warning: {s} has multiple values\n", .{k});
            c.die("could not set '{s}' to '{s}'", .{ k, p[1] });
        }
        try e.change(k, p[1], append, .{});
    }
    try e.publish();
}
fn relocate(c: *Ctx, r: *Repo, cfg: Config, old: Str, new: ?Str) !void {
    if (!exists(cfg, old)) err(c, 2, "No such remote: '{s}'", .{old});
    if (new) |n| validate(c, cfg, n);
    const sec = fmt(c, "remote.{s}", .{old});
    const prefix = fmt(c, "refs/remotes/{s}/", .{old});
    const dest = if (new) |n| fmt(c, "refs/remotes/{s}/", .{n}) else "";
    var e = try Editor.init(c, r);
    try e.section(sec, if (new) |n| fmt(c, "remote.{s}", .{n}) else null);
    const local = try @import("config.zig").parse(c.gpa, e.original);
    var mapped = false;
    for (local.entries.items) |item| {
        if (eq(item.value, old)) {
            if (eq(item.name, "remote.pushdefault")) try e.set("remote.pushDefault", new);
            if (starts(item.section, "branch.") and eq(item.key, "pushremote")) try e.set(fmt(c, "{s}.pushRemote", .{item.section}), new);
        }
        if (eq(item.section, sec) and eq(item.key, "fetch") and mem.indexOf(u8, item.value, prefix) != null) mapped = true;
        if (new) |n| {
            if (eq(item.section, sec) and eq(item.key, "fetch")) {
                const value = try mem.replaceOwned(u8, c.gpa, item.value, prefix, dest);
                try e.change(fmt(c, "remote.{s}.fetch", .{n}), value, false, .{ .fixed = item.value });
            }
        }
        if (starts(item.section, "branch.") and eq(item.key, "remote") and eq(item.value, old)) {
            try e.set(item.name, new);
            if (new == null and cfg.get(item.section, "merge") != null) try e.set(fmt(c, "{s}.merge", .{item.section}), null);
        }
    }
    var store: refs.Store = .{ .repo = r };
    var updates: Updates = .empty;
    for (try store.list()) |ref| {
        if (!mapped or !starts(ref.name, prefix)) continue;
        if (new != null) {
            const name = fmt(c, "{s}{s}", .{ dest, ref.name[prefix.len..] });
            if ((try store.raw(name)).oid != null) return error.DestinationExists;
            if (ref.value.target) |sym| {
                if (!starts(sym, prefix)) return error.InvalidTarget;
                try updates.append(c.gpa, .{ .name = name, .target = fmt(c, "{s}{s}", .{ dest, sym[prefix.len..] }), .no_deref = true });
            } else try updates.append(c.gpa, .{ .name = name, .new = ref.value.oid, .old = .{ .algo = r.algo }, .no_deref = true });
        }
        try updates.append(c.gpa, .{ .name = ref.name, .old = if (ref.value.target == null) ref.value.oid else null, .new = .{ .algo = r.algo }, .no_deref = true });
    }
    var tx = try @import("cmd_refs.zig").transaction(c, r, "remote", false);
    defer tx.deinit();
    try tx.prepare(updates.items);
    try e.publish();
    try tx.commitAtomic();
}
fn openLocal(c: *Ctx, url: Str) !Repo {
    const p = try @import("cmd_transport.zig").localPath(c, url);
    const dot = try std.fs.path.join(c.gpa, &.{ p, ".git" });
    return t.open(c, dot) catch t.open(c, p);
}
fn inspect(c: *Ctx, r: *Repo, cfg: Config, name: Str, prune: bool, offline: bool) !void {
    const sec = fmt(c, "remote.{s}", .{name});
    const urls_list = try values(c, cfg, sec, "url");
    const url = if (urls_list.len > 0) urls_list[0] else name;
    const prefix = fmt(c, "refs/remotes/{s}/", .{name});
    var local: refs.Store = .{ .repo = r };
    var remote: Repo = undefined;
    var other: refs.Store = .{ .repo = &remote };
    const query = prune or !offline;
    if (query) remote = openLocal(c, url) catch c.die("'{s}' does not appear to be a git repository\nfatal: Could not read from remote repository.\n\nPlease make sure you have the correct access rights\nand the repository exists.", .{url});
    defer if (query) remote.deinit();
    const tracks = try values(c, cfg, sec, "fetch");
    var updates: Updates = .empty;
    var branches: List = .empty;
    var width: usize = 0;
    for (try local.list()) |ref| {
        if (!starts(ref.name, prefix) or ref.value.target != null) continue;
        const b = ref.name[prefix.len..];
        if (!query) try branches.append(c.gpa, b);
        if (!prune) continue;
        var tracked = false;
        for (tracks) |pattern| if (eq(pattern, spec(c, name, "*", false)) or eq(pattern, spec(c, name, b, false))) {
            tracked = true;
        };
        if (!tracked or (try other.raw(fmt(c, "refs/heads/{s}", .{b}))).oid != null) continue;
        try updates.append(c.gpa, .{ .name = ref.name, .old = ref.value.oid, .new = .{ .algo = r.algo }, .no_deref = true });
    }
    if (prune) {
        if (updates.items.len == 0) return;
        if (!offline) try writeRefs(c, r, updates.items);
        try c.out.print("Pruning {s}\nURL: {s}\n", .{ name, url });
        for (updates.items) |u| try c.out.print(" * [{s}] {s}\n", .{ if (offline) @as(Str, "would prune") else "pruned", u.name[13..] });
        return;
    }
    try c.out.print("* remote {s}\n  Fetch URL: {s}\n", .{ name, url });
    const push = try values(c, cfg, sec, "pushurl");
    if (push.len == 0) try c.out.print("  Push  URL: {s}\n", .{url});
    for (push) |v| try c.out.print("  Push  URL: {s}\n", .{v});
    var head: Str = "(not queried)";
    if (query) {
        const h = try other.follow("HEAD");
        head = if (h.value.oid != null and starts(h.name, "refs/heads/")) h.name[11..] else "(unknown)";
        for (try other.list()) |ref| {
            if (!starts(ref.name, "refs/heads/")) continue;
            const b = ref.name[11..];
            for (tracks) |pattern| if (eq(pattern, spec(c, name, "*", false)) or eq(pattern, spec(c, name, b, false))) {
                try branches.append(c.gpa, b);
                width = @max(width, b.len);
                break;
            };
        }
    }
    try c.out.print("  HEAD branch: {s}\n", .{head});
    if (branches.items.len > 0) try c.out.print("  Remote branch{s}:{s}\n", .{ if (branches.items.len == 1) @as(Str, "") else "es", if (query) @as(Str, "") else " (status not queried)" });
    for (branches.items) |b| {
        try c.out.print("    {s}", .{b});
        if (query) {
            try c.out.splatByteAll(' ', width - b.len + 1);
            if ((try local.raw(fmt(c, "{s}{s}", .{ prefix, b }))).oid != null) try c.out.writeAll("tracked") else try c.out.print("new (next fetch will store in remotes/{s})", .{name});
        }
        try c.out.writeByte('\n');
    }
    for (cfg.entries.items) |e| {
        if (!starts(e.section, "branch.") or !eq(e.key, "remote") or !eq(e.value, name)) continue;
        const merge = cfg.get(e.section, "merge") orelse continue;
        if (starts(merge, "refs/heads/")) try c.out.print("  Local branch configured for 'git pull':\n    {s} merges with remote {s}\n", .{ e.section[7..], merge[11..] });
    }
    if (!query) return c.out.writeAll("  Local ref configured for 'git push' (status not queried):\n    (matching) pushes to (matching)\n");
    for (try local.list()) |ref| {
        if (!starts(ref.name, "refs/heads/")) continue;
        const id = (try other.raw(ref.name)).oid orelse continue;
        const b = ref.name[11..];
        try c.out.print("  Local ref configured for 'git push':\n    {s} pushes to {s} ({s})\n", .{ b, b, if (id.eql(ref.value.oid.?)) @as(Str, "up to date") else "local out of date" });
    }
}
pub fn run(c: *Ctx, argv: Args) void {
    execute(c, argv) catch |e| switch (e) {
        error.Reported => c.exit(128),
        else => c.die("remote: {t}", .{e}),
    };
}
fn execute(c: *Ctx, argv: Args) !void {
    var r = c.openRepo();
    defer r.deinit();
    const cfg = try @import("cmd_config.zig").read(c, &r);
    const verbose = argv.len > 0 and (eq(argv[0], "-v") or eq(argv[0], "--verbose"));
    const words = argv[@intFromBool(verbose)..];
    if (words.len == 0) return listRemotes(c, cfg, verbose);
    const op = words[0];
    const args = words[1..];
    if (eq(op, "add")) return add(c, &r, cfg, args);
    if (eq(op, "set-url") or eq(op, "get-url")) return urlCommand(c, &r, cfg, args, eq(op, "get-url"));
    if (eq(op, "show") or eq(op, "prune")) {
        const prune = eq(op, "prune");
        var offline = false;
        var names: List = .empty;
        for (args) |o| {
            if (eq(o, "-n") or eq(o, "--dry-run")) offline = true else if (starts(o, "-")) c.usage(usage) else try names.append(c.gpa, o);
        }
        if (names.items.len == 0 and !prune) return listRemotes(c, cfg, verbose);
        if (names.items.len == 0) c.usage(usage);
        for (names.items) |n| try inspect(c, &r, cfg, n, prune, offline);
        return;
    }
    if (args.len == 0) {
        if (!eq(op, "rename") and !eq(op, "remove") and !eq(op, "rm") and !eq(op, "set-head")) try c.err.print("error: unknown subcommand: '{s}'\n", .{op});
        c.usage(usage);
    }
    const reversed = eq(op, "set-head") and args.len == 2 and starts(args[0], "-");
    const name = args[@intFromBool(reversed)];
    if (eq(op, "rename") and args.len == 2) return relocate(c, &r, cfg, name, args[1]);
    if ((eq(op, "remove") or eq(op, "rm")) and args.len == 1) return relocate(c, &r, cfg, name, null);
    if (eq(op, "set-head") and args.len == 2) {
        var b: Str = args[@intFromBool(!reversed)];
        if (eq(b, "-d") or eq(b, "--delete")) return setHead(c, &r, name, null);
        const auto = eq(b, "-a") or eq(b, "--auto");
        if (auto) {
            var dest = try openLocal(c, cfg.get(fmt(c, "remote.{s}", .{name}), "url") orelse name);
            defer dest.deinit();
            var other: refs.Store = .{ .repo = &dest };
            const h = try other.follow("HEAD");
            if (h.value.oid == null or !starts(h.name, "refs/heads/")) err(c, 1, "Cannot determine remote HEAD", .{});
            b = h.name[11..];
        }
        var store: refs.Store = .{ .repo = &r };
        const target = fmt(c, "refs/remotes/{s}/{s}", .{ name, b });
        if (!refs.valid(target, false, false) or (try store.raw(target)).oid == null) err(c, 1, "Not a valid ref: {s}", .{target});
        try setHead(c, &r, name, b);
        if (auto) try c.out.print("{s}/HEAD set to {s}\n", .{ name, b });
        return;
    }
    c.usage(usage);
}
