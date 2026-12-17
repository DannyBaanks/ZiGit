//! Process-level options precede command dispatch. Only an unclaimed name
//! is eligible for alias expansion. All strings live in the command arena.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const repo = @import("repo.zig");
const config = @import("cmd_config.zig");
const params = @import("cli_config.zig");
const Str = []const u8;
const Word = [:0]const u8;
const Args = []const Word;
const mem = std.mem;
const path = std.fs.path;
const eq = @import("transport.zig").eq;
const starts = @import("transport.zig").starts;
const usage = "git [-v | --version] [-h | --help] [-C <path>] [-c <name>=<value>]\n" ++
    "           [--exec-path[=<path>]] [--html-path] [--man-path] [--info-path]\n" ++
    "           [-p | --paginate | -P | --no-pager] [--no-replace-objects] [--bare]\n" ++
    "           [--git-dir=<path>] [--work-tree=<path>] [--namespace=<name>]\n" ++
    "           [--config-env=<name>=<envvar>] <command> [<args>]";

pub const Front = struct {
    ctx: *Ctx,
    env: *std.process.Environ.Map,
    chain: std.ArrayList(Str) = .empty,
    bare: bool = false,

    fn invalid(self: *Front, comptime msg: Str, args: anytype) noreturn {
        self.ctx.err.print(msg ++ "\n", args) catch {};
        self.ctx.usage(usage);
    }
    fn override(self: *Front, raw: Str, from_env: bool) !void {
        const a = self.ctx.gpa;
        const i = if (from_env) mem.lastIndexOfScalar(u8, raw, '=') orelse self.ctx.die("invalid config format: {s}", .{raw}) else mem.indexOfScalar(u8, raw, '=') orelse raw.len;
        const k = raw[0..i];
        const value = if (i == raw.len) "" else try params.quote(a, if (from_env) self.env.get(raw[i + 1 ..]) orelse self.ctx.die("missing environment variable '{s}' for configuration '{s}'", .{ raw[i + 1 ..], k }) else raw[i + 1 ..]);
        const old = self.env.get("GIT_CONFIG_PARAMETERS") orelse "";
        try self.env.put("GIT_CONFIG_PARAMETERS", try mem.concat(a, u8, &.{ old, if (old.len == 0) "" else " ", try params.quote(a, k), "=", value }));
    }

    pub fn parse(self: *Front, words: Args) !Args {
        const c = self.ctx;
        const a = c.gpa;
        var rest = words;
        while (rest.len > 0 and starts(rest[0], "-")) {
            const flag = rest[0];
            rest = rest[1..];
            if (eq(flag, "--version") or eq(flag, "-v")) {
                try c.out.writeAll("git version 2.43.0\n");
                c.exit(0);
            }
            if (eq(flag, "--help") or eq(flag, "-h")) return self.help(rest);
            if (eq(flag, "--list-cmds=builtins")) {
                var names = mem.tokenizeScalar(u8, @import("cli_help.zig").commands, ' ');
                while (names.next()) |n| try c.out.print("{s}\n", .{n});
                c.exit(0);
            }
            if (eq(flag, "--exec-path")) {
                try c.out.print("{s}\n", .{self.env.get("GIT_EXEC_PATH") orelse "/usr/lib/git-core"});
                c.exit(0);
            }
            if (eq(flag, "-p") or eq(flag, "-P") or eq(flag, "--paginate") or eq(flag, "--no-pager")) continue;
            if (eq(flag, "-c")) {
                if (rest.len == 0) self.invalid("-c expects a configuration string", .{});
                try self.override(rest[0], false);
                rest = rest[1..];
                continue;
            }
            if (self.chain.items.len != 0) c.die("alias '{s}' changes environment variables.\nYou can use '!git' in the alias to do this", .{self.chain.getLast()});
            if (eq(flag, "--bare")) {
                self.bare = true;
                continue;
            }
            if (eq(flag, "--no-replace-objects")) {
                try self.env.put("GIT_NO_REPLACE_OBJECTS", "1");
                continue;
            }
            if (eq(flag, "--no-optional-locks")) {
                try self.env.put("GIT_OPTIONAL_LOCKS", "0");
                continue;
            }
            const key = mem.sliceTo(flag, '=');
            const dest: Str = if (eq(key, "--git-dir")) "GIT_DIR" else if (eq(key, "--work-tree")) "GIT_WORK_TREE" else if (eq(key, "--namespace")) "GIT_NAMESPACE" else if (eq(key, "--exec-path")) "GIT_EXEC_PATH" else if (eq(key, "--config-env") or eq(flag, "-C")) "" else self.invalid("unknown option: {s}", .{flag});
            const value = if (key.len < flag.len) flag[key.len + 1 ..] else blk: {
                if (rest.len == 0) self.invalid("no directory given for '{s}' option", .{key});
                const v = rest[0];
                rest = rest[1..];
                break :blk v;
            };
            if (eq(key, "-C")) {
                if (value.len != 0) std.process.setCurrentPath(c.io, value) catch |err| c.die("cannot change to '{s}': {s}", .{ value, switch (err) {
                    error.NotDir => "Not a directory",
                    error.AccessDenied => "Permission denied",
                    else => "No such file or directory",
                } });
            } else if (eq(key, "--config-env")) try self.override(value, true) else try self.env.put(dest, value);
        }
        if (rest.len == 0) {
            try @import("cli_help.zig").run(c, &.{}, usage);
            c.exit(1);
        }
        if (self.bare) {
            if (eq(rest[0], "init")) return mem.concat(a, Word, &.{ &.{ "init", "--bare" }, rest[1..] });
            if (!self.env.contains("GIT_DIR")) try self.env.put("GIT_DIR", try std.process.currentPathAlloc(c.io, a));
        }
        if (eq(rest[0], "rev-parse")) if (self.env.get("GIT_WORK_TREE")) |w| {
            const abs = try path.resolve(a, &.{ try std.process.currentPathAlloc(c.io, a), w });
            std.Io.Dir.cwd().access(c.io, path.dirname(abs) orelse "/", .{}) catch c.die("Invalid path '{s}': No such file or directory", .{abs});
        };
        if (eq(rest[0], "help")) return self.help(rest[1..]);
        if (rest.len == 2 and eq(rest[1], "-h")) try @import("cli_help.zig").short(c, rest[0]);
        if (@import("export_replace.zig").rawCommand(rest[0])) try self.env.put("GIT_NO_REPLACE_OBJECTS", "1");
        if (!eq(rest[0], "init")) try @import("cli_discovery.zig").check(c);
        return rest;
    }

    fn help(self: *Front, args: Args) !Args {
        const c = self.ctx;
        if (args.len > 0 and !starts(args[0], "-")) return mem.concat(c.gpa, Word, &.{ args[0..1], &.{"-h"} });
        try @import("cli_help.zig").run(c, args, usage);
        c.exit(0);
    }

    pub fn expand(self: *Front, words: Args) !Args {
        const c = self.ctx;
        const a = c.gpa;
        const name = words[0];
        const here = try std.process.currentPathAlloc(c.io, a);
        const dir: ?Str = if (self.env.get("GIT_DIR")) |d| try path.resolve(a, &.{ here, d }) else repo.discover(c.io, a, here, self.env.get("GIT_CEILING_DIRECTORIES")) catch null;
        const cfg = if (dir) |d| try config.effective(c, d) else try config.read(c, null);
        const alias = cfg.get("alias", name) orelse {
            if (self.chain.items.len != 0) try c.err.print("expansion of alias '{s}' failed; '{s}' is not a git command\n", .{ self.chain.getLast(), name }) else try @import("cli_help.zig").unknown(c, name);
            c.exit(1);
        };
        if (words.len == 2 and (eq(words[1], "--help"))) {
            try c.out.print("'{s}' is aliased to '{s}'\n", .{ name, alias });
            c.exit(0);
        }
        for (self.chain.items, 0..) |item, i| if (eq(item, name)) {
            if (i + 1 == self.chain.items.len) c.die("recursive alias: {s}", .{name});
            try c.err.print("fatal: alias loop detected: expansion of '{s}' does not terminate:\n", .{self.chain.items[0]});
            for (self.chain.items, 0..) |entry, j| try c.err.print("  {s}{s}\n", .{ entry, if (i == j) @as(Str, " <==") else if (j + 1 == self.chain.items.len) @as(Str, " ==>") else "" });
            c.exit(128);
        };
        if (starts(alias, "!")) {
            var root: Str = here;
            if (self.env.get("GIT_WORK_TREE")) |w| root = try path.resolve(a, &.{ here, w }) else if (dir) |d| {
                if (!self.env.contains("GIT_DIR") and eq(path.basename(d), ".git")) root = path.dirname(d).?;
            }
            const prefix = if (here.len > root.len and starts(here, root) and here[root.len] == '/') try mem.concat(a, u8, &.{ here[root.len + 1 ..], "/" }) else "";
            try self.env.put("GIT_PREFIX", prefix);
            const script = if (words.len > 1) try mem.concat(a, u8, &.{ alias[1..], " \"$@\"" }) else alias[1..];
            const argv = try mem.concat(a, Str, &.{ &.{ "/bin/sh", "-c", script, alias[1..] }, words[1..] });
            var child = try std.process.spawn(c.io, .{ .argv = argv, .cwd = .{ .path = root }, .environ_map = self.env });
            c.exit(switch (try child.wait(c.io)) {
                .exited => |code| code,
                else => 128,
            });
        }
        try self.chain.append(a, name);
        var result: std.ArrayList(Word) = .empty;
        var quote: u8 = 0;
        var buf: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < alias.len) : (i += 1) {
            const ch = alias[i];
            if (quote == 0 and std.ascii.isWhitespace(ch)) {
                try result.append(a, try buf.toOwnedSliceSentinel(a, 0));
                while (i + 1 < alias.len and std.ascii.isWhitespace(alias[i + 1])) i += 1;
            } else if (quote == 0 and (ch == '\'' or ch == '"')) quote = ch else if (ch == quote) quote = 0 else if (ch == '\\' and quote != '\'') {
                i += 1;
                if (i == alias.len) c.die("bad alias.{s} string: cmdline ends with \\", .{name});
                try buf.append(a, alias[i]);
            } else try buf.append(a, ch);
        }
        if (quote != 0) c.die("bad alias.{s} string: unclosed quote", .{name});
        try result.append(a, try buf.toOwnedSliceSentinel(a, 0));
        try result.appendSlice(a, words[1..]);
        return result.items;
    }
};
