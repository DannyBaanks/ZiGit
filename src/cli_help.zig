const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const eq = @import("transport.zig").eq;
const commands = "add branch cat-file check-ignore checkout cherry-pick clean clone commit config describe diff fetch fsck gc grep help init log ls-files ls-remote merge mv pull push rebase reflog remote repack reset restore rev-parse revert rm show stash status switch tag version";
pub fn unknown(c: *Ctx, name: Str) !void {
    try c.err.print("git: '{s}' is not a git command. See 'git --help'.\n", .{name});
    var names = std.mem.tokenizeScalar(u8, commands, ' ');
    var matches: std.ArrayList(Str) = .empty;
    while (names.next()) |cmd| {
        if (name.len > cmd.len + 1 or name.len + 1 < cmd.len) continue;
        var i: usize = 0;
        while (i < @min(cmd.len, name.len) and name[i] == cmd[i]) i += 1;
        if (i == @min(cmd.len, name.len) or (name.len == cmd.len and (eq(name[i + 1 ..], cmd[i + 1 ..]) or (i + 1 < name.len and name[i] == cmd[i + 1] and name[i + 1] == cmd[i] and eq(name[i + 2 ..], cmd[i + 2 ..])))) or (name.len > cmd.len and eq(name[i + 1 ..], cmd[i..])) or (cmd.len > name.len and eq(name[i..], cmd[i + 1 ..]))) try matches.append(c.gpa, cmd);
    }
    if (matches.items.len != 0) try c.err.writeAll(if (matches.items.len == 1) "\nThe most similar command is\n" else "\nThe most similar commands are\n");
    for (matches.items) |m| try c.err.print("\t{s}\n", .{m});
}
pub fn short(c: *Ctx, cmd: Str) !void {
    if (eq(cmd, "init")) try c.out.writeAll(
        \\usage: git init [-q | --quiet] [--bare] [--template=<template-directory>]
        \\                [--separate-git-dir <git-dir>] [--object-format=<format>]
        \\                [-b <branch-name> | --initial-branch=<branch-name>]
        \\                [--shared[=<permissions>]] [<directory>]
        \\
        \\    --[no-]template <template-directory>
        \\                          directory from which templates will be used
        \\    --[no-]bare           create a bare repository
        \\    --shared[=<permissions>]
        \\                          specify that the git repository is to be shared amongst several users
        \\    -q, --[no-]quiet      be quiet
        \\    --[no-]separate-git-dir <gitdir>
        \\                          separate git dir from working tree
        \\    -b, --[no-]initial-branch <name>
        \\                          override the name of the initial branch
        \\    --[no-]object-format <hash>
        \\                          specify the hash algorithm to use
        \\
        \\
    ) else return;
    c.exit(129);
}
pub fn run(c: *Ctx, args: []const [:0]const u8, usage: Str) !void {
    if (args.len == 0) {
        try c.out.print("usage: {s}\n\n{s}\n", .{ usage, commands });
        return;
    }
    if ((eq(args[0], "-a") or eq(args[0], "--all")) and (args.len == 1 or (args.len == 2 and eq(args[1], "--no-verbose")))) {
        try c.out.print("{s}\n", .{commands});
        return;
    }
    if (args.len == 1 and (eq(args[0], "-g") or eq(args[0], "--guides"))) {
        try c.out.writeAll("The Git concept guides are:\n   everyday\n   revisions\n   tutorial\n");
        return;
    }
    c.usage("git help [-a | -g] [<command>]");
}
