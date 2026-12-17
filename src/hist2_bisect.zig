//! Bisection state is reconstructed from the per-worktree files and refs
//! on every invocation, so sessions can alternate between implementations.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;
const Args = @import("cmd_hist2.zig").Args;
const Words = std.ArrayList([:0]const u8);
const Oid = @import("object.zig").Oid;
const Ids = std.ArrayList(Oid);
const refs = @import("refs.zig");
const log = @import("log.zig");
const ci = @import("cmd_index.zig");
const State = ci.State;
const merge = @import("merge.zig");
const hex = merge.hex;
const branch = @import("checkout_branch.zig");
const fmt = branch.fmt;
const Batch = @import("merge_store.zig").Batch;
const weights = @import("hist2_weights.zig");
const eq = @import("history.zig").eq;
const starts = @import("history.zig").starts;
const cli = @import("cli_config.zig");
const files = [_]Str{ "BISECT_START", "BISECT_LOG", "BISECT_NAMES", "BISECT_TERMS", "BISECT_FIRST_PARENT", "BISECT_HEAD", "BISECT_EXPECTED_REV", "BISECT_ANCESTORS_OK", "BISECT_RUN" };

fn fail(s: *State, comptime msg: Str, args: anytype) error{Refused} {
    s.ctx.err.print("error: " ++ msg ++ "\n", args) catch {};
    return error.Refused;
}
fn value(s: *State, name: Str) !?Str {
    return mem.trimEnd(u8, try merge.read(s, name) orelse return null, "\r\n");
}
fn quoted(s: *State, args: Args) !Str {
    var buf: std.Io.Writer.Allocating = .init(s.ctx.gpa);
    for (args) |arg| try buf.writer.print(" {s}", .{try cli.quote(s.ctx.gpa, arg)});
    return buf.written();
}
fn words(s: *State, line: Str) !Args {
    var rest = mem.trim(u8, line, " \r\n\t");
    var result: Words = .empty;
    const a = s.ctx.gpa;
    while (rest.len > 0) {
        const arg = if (rest[0] == 39) try cli.unquote(a, &rest) else blk: {
            const part = mem.sliceTo(rest, ' ');
            rest = rest[part.len..];
            break :blk part;
        };
        try result.append(a, try a.dupeZ(u8, arg));
        rest = mem.trimStart(u8, rest, " ");
    }
    return result.items;
}
fn title(s: *State, id: Oid) !Str {
    return (try log.Message.parse(s.ctx.gpa, (try log.Record.read(s.repo, id)).message)).subject;
}
fn valid(term: Str, old: bool) bool {
    for ([_]Str{ "help", "start", "terms", "skip", "next", "finish", "run", "reset", "visualize", "view", "replay", "log" }) |cmd| if (eq(term, cmd)) return false;
    if (old and (eq(term, "bad") or eq(term, "new"))) return false;
    if (!old and (eq(term, "good") or eq(term, "old"))) return false;
    return refs.valid(term, true, false);
}

const Session = struct {
    s: *State,
    start: Str,
    new: Str = "bad",
    old: Str = "good",
    terms: bool = false,
    first: bool = false,
    no_checkout: bool = false,
    paths: Args = &.{},
    head: Oid,
    bad: ?Oid = null,
    good: Ids = .empty,
    skip: Ids = .empty,
    updates: std.ArrayList(refs.Update) = .empty,
    journal: std.Io.Writer.Allocating,
    out: std.Io.Writer.Allocating,
    fresh: bool = false,
    done: bool = false,
    code: u8 = 0,
    expected: ?Oid = null,
    ancestors: bool = false,
    target: ?Oid = null,

    fn init(s: *State) !Session {
        const head = try branch.commit(s, "HEAD");
        return .{ .s = s, .head = head, .start = try branch.current(s) orelse hex(s, head), .journal = .init(s.ctx.gpa), .out = .init(s.ctx.gpa) };
    }
    fn load(s: *State) !?Session {
        const start = try value(s, "BISECT_START") orelse return null;
        var b = try init(s);
        b.start = start;
        if (try value(s, "BISECT_TERMS")) |t| {
            var it = mem.tokenizeScalar(u8, t, '\n');
            b.new = it.next() orelse return error.BadTerms;
            b.old = it.next() orelse return error.BadTerms;
            b.terms = true;
        }
        b.first = try value(s, "BISECT_FIRST_PARENT") != null;
        b.ancestors = try value(s, "BISECT_ANCESTORS_OK") != null;
        if (try value(s, "BISECT_EXPECTED_REV")) |name| b.expected = try Oid.parseHex(s.repo.algo, name);
        if (try value(s, "BISECT_HEAD")) |name| {
            b.no_checkout = true;
            b.head = try Oid.parseHex(s.repo.algo, name);
        }
        b.paths = try words(s, try value(s, "BISECT_NAMES") orelse "");
        try b.journal.writer.writeAll(try merge.read(s, "BISECT_LOG") orelse "");
        var store = refs.Store{ .repo = s.repo };
        const good = fmt(s, "refs/bisect/{s}-", .{b.old});
        const bad = fmt(s, "refs/bisect/{s}", .{b.new});
        for (try store.list()) |ref| {
            const id = ref.value.oid orelse continue;
            if (eq(ref.name, bad)) b.bad = id else if (starts(ref.name, good)) try b.good.append(s.ctx.gpa, id) else if (starts(ref.name, "refs/bisect/skip-")) try b.skip.append(s.ctx.gpa, id);
        }
        return b;
    }
    fn begin(b: *Session, args: Args) !void {
        const s = b.s;
        const a = s.ctx.gpa;
        b.fresh = true;
        b.no_checkout = ci.enabled(s.cfg.get("core", "bare"), false);
        var revs: Ids = .empty;
        var i: usize = 0;
        const delim = for (args, 0..) |arg, j| {
            if (eq(arg, "--")) break j;
        } else args.len;
        if (delim < args.len) b.paths = args[delim..];
        while (i < delim) : (i += 1) {
            const v = args[i];
            const opt = mem.sliceTo(v, '=');
            if (eq(v, "--no-checkout")) b.no_checkout = true else if (eq(v, "--first-parent")) b.first = true else if (eq(opt, "--term-old") or eq(opt, "--term-good") or eq(opt, "--term-new") or eq(opt, "--term-bad")) {
                const term = if (v.len > opt.len) v[opt.len + 1 ..] else blk: {
                    i += 1;
                    if (i >= delim) return error.Usage;
                    break :blk args[i];
                };
                const old = eq(opt, "--term-old") or eq(opt, "--term-good");
                if (!valid(term, old)) return fail(s, "invalid term: {s}", .{term});
                if (old) b.old = term else b.new = term;
                b.terms = true;
            } else {
                const id = branch.commit(s, v) catch {
                    if (delim < args.len) return s.fatal("'{s}' does not appear to be a valid revision", .{v});
                    if (args.len - i > 1) b.paths = args[i..];
                    break;
                };
                try revs.append(a, id);
            }
        }
        if (eq(b.new, b.old)) return fail(s, "please use two different terms", .{});
        for (revs.items, 0..) |id, k| try b.mark(if (k == 0) b.new else b.old, id);
        try b.journal.writer.print("git bisect start{s}\n", .{try quoted(s, args)});
    }
    fn mark(b: *Session, term: Str, id: Oid) !void {
        const s = b.s;
        const a = s.ctx.gpa;
        if (!b.terms and !eq(term, "skip")) {
            if (eq(term, "old") or eq(term, "new")) {
                b.old = "old";
                b.new = "new";
            }
            b.terms = true;
        }
        const bad = eq(term, b.new);
        if (!bad and !eq(term, b.old) and !eq(term, "skip")) return fail(s, "Invalid command: you're currently in a {s}/{s} bisect", .{ b.new, b.old });
        const name = if (bad) fmt(s, "refs/bisect/{s}", .{term}) else fmt(s, "refs/bisect/{s}-{s}", .{ term, hex(s, id) });
        if (bad) b.bad = id else {
            const list = if (eq(term, "skip")) &b.skip else &b.good;
            if (!weights.contains(list.items, id)) try list.append(a, id);
        }
        if (b.expected) |expected| if (!id.eql(expected)) {
            b.expected = null;
            b.ancestors = false;
        };
        for (b.updates.items) |*change| {
            if (eq(change.name, name)) {
                change.new = id;
                break;
            }
        } else try b.updates.append(a, .{ .name = name, .new = id });
        try b.journal.writer.print("# {s}: [{s}] {s}\n", .{ term, hex(s, id), try title(s, id) });
        if (!b.fresh) try b.journal.writer.print("git bisect {s} {s}\n", .{ term, hex(s, id) });
    }
    fn action(b: *Session, term: Str, args: Args) !void {
        const s = b.s;
        if (args.len == 0) return b.mark(term, b.head);
        if ((eq(term, b.new) or eq(term, "new")) and args.len > 1) return fail(s, "'{s}' requires a single revision", .{term});
        for (args) |arg| {
            if (eq(term, "skip")) if (mem.indexOf(u8, arg, "..")) |at| {
                var walk = log.Walker{ .repo = s.repo };
                try walk.exclude(try branch.commit(s, if (at == 0) "HEAD" else arg[0..at]));
                try walk.include(try branch.commit(s, if (at + 2 == arg.len) "HEAD" else arg[at + 2 ..]));
                for (try walk.walk(.{})) |rec| try b.mark(term, rec.oid);
                continue;
            };
            try b.mark(term, branch.commit(s, arg) catch return fail(s, "Bad rev input: {s}", .{arg}));
        }
    }
    fn step(b: *Session, force: bool) !void {
        const s = b.s;
        const w = &b.out.writer;
        const n = b.good.items.len;
        if (b.bad == null or (n == 0 and !force)) {
            if (force) return fail(s, "you need to give me at least one bad revision", .{});
            const status = if (b.bad != null) "good commit(s), bad commit known" else if (n == 0) "both good and bad commits" else fmt(s, "bad commit, {d} good commit{s} known", .{ n, if (n == 1) @as(Str, "") else "s" });
            try w.print("status: waiting for {s}\n", .{status});
            try b.journal.writer.print("# status: waiting for {s}\n", .{status});
            return;
        }
        const bad = b.bad.?;
        if (!b.ancestors) {
            for (b.good.items) |id| {
                const bases = try @import("merge_base.zig").bases(s.repo, &.{ bad, id }, .normal);
                for (bases) |base| {
                    if (base.eql(bad)) {
                        if (b.expected != null and b.expected.?.eql(base)) return fail(s, "the merge base {s} is {s}.\nThis means the bug has been fixed between {s} and [{s}].", .{ hex(s, base), b.new, hex(s, base), hex(s, id) });
                        try s.ctx.err.writeAll("Some good revs are not ancestors of the bad rev.\ngit bisect cannot work properly in this case.\nMaybe you mistook good and bad revs?\n");
                        return error.Refused;
                    }
                    if (weights.contains(b.good.items, base)) continue;
                    if (weights.contains(b.skip.items, base)) {
                        try s.ctx.err.print("warning: the merge base between {s} and {s} must be skipped.\n", .{ hex(s, bad), hex(s, id) });
                        continue;
                    }
                    try w.writeAll("Bisecting: a merge base must be tested\n");
                    return b.trial(base);
                }
            }
            b.ancestors = true;
        }
        const paths = if (b.paths.len > 0 and eq(b.paths[0], "--")) b.paths[1..] else b.paths;
        const choice = try weights.choose(s.repo, bad, b.good.items, b.skip.items, b.first, paths) orelse {
            try s.ctx.err.writeAll("No testable commit found.\nMaybe you started with bad path arguments?\n");
            b.code = 4;
            return;
        };
        if (choice.possible.len > 0) {
            try w.print("There are only 'skip'ped commits left to test.\nThe first {s} commit could be any of:\n", .{b.new});
            try b.journal.writer.writeAll("# only skipped commits left to test\n");
            for (choice.possible) |item| if (!item.id.eql(bad)) try w.print("{s}\n", .{hex(s, item.id)});
            try w.print("{s}\nWe cannot bisect more!\n", .{hex(s, bad)});
            for (0..choice.possible.len) |i| {
                const id = choice.possible[choice.possible.len - i - 1].id;
                try b.journal.writer.print("# possible first {s} commit: [{s}] {s}\n", .{ b.new, hex(s, id), try title(s, id) });
            }
            b.code = 2;
            return;
        }
        if (choice.id.eql(bad)) {
            b.done = true;
            try w.print("{s} is the first {s} commit\n", .{ hex(s, bad), b.new });
            var sub = s.ctx.*;
            sub.out = w;
            @import("cmd_log.zig").show(&sub, &.{ "--stat", "--summary", try sub.gpa.dupeZ(u8, hex(s, bad)) });
            try b.journal.writer.print("# first {s} commit: [{s}] {s}\n", .{ b.new, hex(s, bad), try title(s, bad) });
            return;
        }
        try w.print("Bisecting: {d} revision{s} left to test after this (roughly {d} step{s})\n", .{ choice.remaining, if (choice.remaining == 1) @as(Str, "") else "s", choice.steps, if (choice.steps == 1) @as(Str, "") else "s" });
        try b.trial(choice.id);
    }
    fn trial(b: *Session, id: Oid) !void {
        b.expected = id;
        b.target = id;
        try b.out.writer.print("[{s}] {s}\n", .{ hex(b.s, id), try title(b.s, id) });
    }

    fn checkout(b: *Session, batch: *Batch, id: Oid, dest: ?Str) !Str {
        const s = b.s;
        const current = try branch.commit(s, "HEAD");
        const from = try branch.current(s) orelse hex(s, current);
        s.report_missing_tree = true;
        const target = try log.Record.read(s.repo, id);
        const tree = merge.tree(s, target.tree) catch |e| if (e == error.MissingObject) return s.fatal("unable to read tree {s}", .{hex(s, target.tree)}) else return e;
        try merge.fastForward(batch, try merge.tree(s, current), tree);
        const change: refs.Update = if (dest) |name| .{ .name = "HEAD", .target = branch.full(s, name) } else .{ .name = "HEAD", .new = id, .no_deref = true };
        try b.updates.append(s.ctx.gpa, change);
        return fmt(s, "checkout: moving from {s} to {s}", .{ from, dest orelse hex(s, id) });
    }
    fn save(b: *Session, running: bool) !void {
        const s = b.s;
        const work = b.target != null and !b.no_checkout;
        var batch: Batch = if (work) try Batch.begin(s) else .{ .s = s, .lock = undefined, .state_only = true };
        defer batch.deinit();
        batch.atomic_refs = true;
        const msg = if (work) try b.checkout(&batch, b.target.?, null) else "";
        try batch.state("BISECT_LOG", b.journal.written());
        if (b.fresh) {
            if (s.repo.common == null and try value(s, "packed-refs") == null) {
                try batch.state("packed-refs", "# pack-refs with: peeled fully-peeled sorted \n");
                if (try value(s, "packed-refs") != null) return error.ConcurrentUpdate;
            }
            try batch.state("BISECT_START", fmt(s, "{s}\n", .{b.start}));
            try batch.state("BISECT_NAMES", fmt(s, "{s}\n", .{try quoted(s, b.paths)}));
            if (b.first) try batch.state("BISECT_FIRST_PARENT", "\n");
        }
        if (b.terms) try batch.state("BISECT_TERMS", fmt(s, "{s}\n{s}\n", .{ b.new, b.old }));
        if (b.no_checkout) try batch.state("BISECT_HEAD", fmt(s, "{s}\n", .{hex(s, b.target orelse b.head)}));
        try batch.state("BISECT_ANCESTORS_OK", if (b.ancestors) "" else null);
        try batch.state("BISECT_EXPECTED_REV", if (b.expected) |id| fmt(s, "{s}\n", .{hex(s, id)}) else null);
        if (running) try batch.state("BISECT_RUN", b.out.written());
        try batch.finish(msg, b.updates.items);
        try s.ctx.out.writeAll(b.out.written());
    }
    fn reset(b: *Session, arg: ?Str, quiet: bool) !void {
        const s = b.s;
        const name = arg orelse b.start;
        const work = !b.no_checkout and !eq(name, "HEAD");
        var batch: Batch = if (work) try Batch.begin(s) else .{ .s = s, .lock = undefined, .state_only = true };
        defer batch.deinit();
        batch.atomic_refs = true;
        var msg: Str = "";
        var notice: Str = "";
        if (work) {
            const id = branch.commit(s, name) catch return fail(s, "'{s}' is not a valid commit", .{name});
            const dest = if ((branch.commit(s, branch.full(s, name)) catch null) != null) name else null;
            const prior = try branch.current(s);
            if (prior == null and !id.eql(b.head)) notice = fmt(s, "Previous HEAD position was {s}\n", .{try branch.summary(s, b.head)});
            if (dest) |d| {
                const label: Str = if (prior != null and eq(prior.?, d)) "Already on" else "Switched to branch";
                notice = fmt(s, "{s}{s} '{s}'\n", .{ notice, label, d });
            } else notice = fmt(s, "{s}HEAD is now at {s}\n", .{ notice, try branch.summary(s, id) });
            msg = try b.checkout(&batch, id, dest);
        }
        var store = refs.Store{ .repo = s.repo };
        for (try store.list()) |ref| if (starts(ref.name, "refs/bisect/")) try b.updates.append(s.ctx.gpa, .{ .name = ref.name, .new = .{ .algo = s.repo.algo } });
        for (files) |file| try batch.state(file, null);
        try batch.finish(msg, b.updates.items);
        if (!quiet) try s.ctx.err.writeAll(notice);
    }
};
fn invoke(s: *State, command: Str) !u8 {
    const ctx = s.ctx;
    var child = try std.process.spawn(ctx.io, .{ .argv = &.{ "/bin/sh", "-c", command, command[1..] }, .cwd = .{ .path = s.root }, .environ_map = ctx.env });
    return switch (try child.wait(ctx.io)) {
        .exited => |c| c,
        else => 128,
    };
}
fn probe(b: *Session, id: Oid) !void {
    const s = b.s;
    var trial = try Session.load(s) orelse return error.BadSession;
    try trial.trial(id);
    try trial.save(false);
}
fn automate(s: *State, args: Args) !void {
    const ctx = s.ctx;
    const command = try quoted(s, args);
    var verified = false;
    while (true) {
        var b = try Session.load(s) orelse return fail(s, "We are not bisecting.", .{});
        if (b.bad == null or b.good.items.len == 0) return fail(s, "Please start a bisection first", .{});
        try ctx.out.print("running{s}\n", .{command});
        try ctx.out.flush();
        const code = try invoke(s, command);
        if (!verified and (code == 126 or code == 127)) {
            try probe(&b, b.good.items[0]);
            try ctx.out.print("running{s}\n", .{command});
            try ctx.out.flush();
            const check = invoke(s, command) catch 255;
            try probe(&b, b.head);
            if (check == code) return fail(s, "bogus exit code {d} for good revision", .{code});
            if (check != 0) return fail(s, "unable to verify{s} on good revision", .{command});
            verified = true;
        }
        if (code >= 128) return fail(s, "bisect run failed: exit code {d} from{s} is < 0 or >= 128", .{ code, command });
        const term = if (code == 0) b.old else if (code == 125) "skip" else b.new;
        if (try value(s, "BISECT_START") == null) return fail(s, "bisect run failed: 'git bisect {s}' exited with error code 1", .{term});
        try b.mark(term, b.head);
        try b.step(false);
        try b.save(true);
        if (b.code != 0) ctx.exit(b.code);
        if (b.done) return ctx.out.print("bisect found first {s} commit\n", .{b.new});
        if (b.target == null or b.target.?.eql(b.head)) return fail(s, "bisect did not advance", .{});
    }
}
fn replay(s: *State, name: Str) !void {
    const data = try std.Io.Dir.cwd().readFileAlloc(s.ctx.io, name, s.ctx.gpa, .unlimited);
    if (try Session.load(s)) |session| {
        var prev = session;
        try prev.reset(null, false);
    } else try s.ctx.out.writeAll("We are not bisecting.\n");
    var lines = mem.tokenizeAny(u8, data, "\n\r");
    while (lines.next()) |line| {
        const rest = if (starts(line, "git bisect ")) line[11..] else if (starts(line, "git-bisect ")) line[11..] else continue;
        const args = try words(s, rest);
        if (args.len == 0) continue;
        if (eq(args[0], "start")) {
            var first = try Session.init(s);
            try first.begin(args[1..]);
            try first.step(false);
            try first.save(false);
        } else {
            var session = try Session.load(s) orelse return error.BadLog;
            try session.action(args[0], args[1..]);
            try session.save(false);
        }
    }
    var b = try Session.load(s) orelse return error.BadLog;
    try b.step(false);
    try b.save(false);
}
pub fn run(s: *State, argv: Args) !void {
    if (argv.len == 0) return error.Usage;
    const ctx = s.ctx;
    const cmd = argv[0];
    const args = argv[1..];
    if (eq(cmd, "reset") and args.len > 1) return fail(s, "'git bisect reset' requires either no argument or a commit", .{});
    if (eq(cmd, "terms") and args.len > 1) return fail(s, "'git bisect terms' requires 0 or 1 argument", .{});
    if (eq(cmd, "next") and args.len != 0) return fail(s, "'git bisect next' requires 0 arguments", .{});
    if (eq(cmd, "replay")) return if (args.len == 0) fail(s, "no logfile given", .{}) else replay(s, args[0]);
    if (eq(cmd, "run")) return if (args.len == 0) fail(s, "'git bisect run' failed: no command provided.", .{}) else automate(s, args);
    var saved = try Session.load(s);
    if (eq(cmd, "reset")) {
        if (saved) |*b| return b.reset(if (args.len == 0) null else args[0], false);
        return ctx.out.writeAll("We are not bisecting.\n");
    }
    if (eq(cmd, "start")) {
        var b = try Session.init(s);
        try b.begin(args);
        if (saved) |*old| {
            b.start = old.start;
            try old.reset(null, true);
            b.head = try branch.commit(s, "HEAD");
        }
        try b.step(false);
        if (b.code != 0) ctx.exit(b.code);
        return b.save(false);
    }
    if (eq(cmd, "log")) return ctx.out.writeAll(try merge.read(s, "BISECT_LOG") orelse return fail(s, "We are not bisecting.", .{}));
    if (saved == null and eq(cmd, "terms")) return fail(s, "no terms defined", .{});
    if (starts(cmd, "-")) ctx.usage("git bisect start [<bad> [<good>...]]\n   or: git bisect visualize");
    var b = saved orelse {
        try ctx.err.writeAll("You need to start by \"git bisect start\"\n\n");
        return error.Refused;
    };
    if (eq(cmd, "terms")) {
        if (!b.terms) return fail(s, "no terms defined", .{});
        if (args.len == 0) return ctx.out.print("Your current terms are {s} for the old state\nand {s} for the new state.\n", .{ b.old, b.new });
        if (eq(args[0], "--term-good") or eq(args[0], "--term-old")) return ctx.out.print("{s}\n", .{b.old});
        if (eq(args[0], "--term-bad") or eq(args[0], "--term-new")) return ctx.out.print("{s}\n", .{b.new});
        return fail(s, "invalid option", .{});
    }
    if (eq(cmd, "view") or eq(cmd, "visualize")) {
        var all: Words = .empty;
        const a = ctx.gpa;
        try all.appendSlice(a, if (args.len > 0 and eq(args[0], "log")) args[1..] else args);
        try all.append(a, try a.dupeZ(u8, hex(s, b.bad orelse return error.Usage)));
        for (b.good.items) |id| try all.append(a, try a.dupeZ(u8, fmt(s, "^{s}", .{hex(s, id)})));
        try all.appendSlice(a, b.paths);
        return @import("cmd_log.zig").run(ctx, all.items, false);
    }
    const force = eq(cmd, "next");
    if (!force) try b.action(cmd, args);
    try b.step(force);
    try b.save(false);
    if (b.code != 0) ctx.exit(b.code);
}
