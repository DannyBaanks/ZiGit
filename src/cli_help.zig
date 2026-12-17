const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const eq = @import("transport.zig").eq;
pub const commands = "add branch cat-file check-ignore check-ref-format checkout checkout-index cherry-pick clone commit commit-tree config count-objects describe diff diff-files diff-index diff-tree fetch for-each-ref fsck gc hash-object help index-pack init log ls-files ls-remote merge merge-base merge-file mktree name-rev pack-objects pack-refs prune prune-packed pull push read-tree rebase receive-pack reflog remote repack reset restore rev-list rev-parse revert rm shortlog show show-index show-ref stash status switch symbolic-ref tag unpack-objects update-index update-ref upload-pack verify-pack version write-tree";
const trailer = "'git help -a' and 'git help -g' list available subcommands and some\nconcept guides. See 'git help <command>' or 'git help <concept>'\nto read about a specific subcommand or concept.\nSee 'git help git' for an overview of the system.\n";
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
    ) else {
        var it = std.mem.tokenizeScalar(u8, commands, ' ');
        while (it.next()) |n| if (eq(cmd, n)) {
            // Builtins that answer a lone `-h` with usage()/usage_with_options()
            // (stderr) before parse_options; measured against git 2.43.
            const to_err = " branch check-ref-format checkout-index commit commit-tree diff diff-files diff-index diff-tree gc index-pack ls-files merge rebase rev-list rev-parse status unpack-objects update-index ";
            const w = if (std.mem.indexOf(u8, to_err, try std.mem.concat(c.gpa, u8, &.{ " ", cmd, " " })) != null) c.err else c.out;
            try c.out.flush();
            try w.print("usage: git {s} [<options>] [<args>]\n", .{cmd});
            c.exit(129);
        };
        return;
    }
    c.exit(129);
}
pub fn run(c: *Ctx, args: []const [:0]const u8, usage: Str) !void {
    if (args.len == 0) {
        try c.out.print("usage: {s}\n\n", .{usage});
        try c.out.writeAll("These are common Git commands used in various situations:\n\n" ++
            "start a working area (see also: git help tutorial)\n   clone     Copy a repository\n   init      Initialize a repository\n\n" ++
            "work on the current change (see also: git help everyday)\n   add       Stage files\n   restore   Restore files\n   rm        Remove files\n\n" ++
            "examine the history and state (see also: git help revisions)\n   diff      Compare trees and files\n   log       Read commit history\n   show      Inspect an object\n   status    List pending changes\n\n" ++
            "grow, mark and tweak your common history\n   branch    Manage branches\n   commit    Save staged changes\n   merge     Combine branches\n   rebase    Replay commits\n   reset     Move HEAD\n   switch    Select a branch\n   tag       Manage tags\n\n" ++
            "collaborate (see also: git help workflows)\n   fetch     Download changes\n   pull      Fetch and integrate changes\n   push      Send changes\n\n" ++ trailer);
        return;
    }
    if ((eq(args[0], "-a") or eq(args[0], "--all")) and (args.len == 1 or (args.len == 2 and eq(args[1], "--no-verbose")))) {
        try c.out.print("{s}\n", .{commands});
        return;
    }
    if (args.len == 1 and (eq(args[0], "-g") or eq(args[0], "--guides"))) {
        try c.out.writeAll("The Git concept guides are:\n   everyday         Common commands\n   revisions        Naming objects\n   tutorial         Getting started\n\n" ++ trailer);
        return;
    }
    if (args.len == 1 and eq(args[0], "-h")) {
        try c.out.writeAll("usage: git help [-a | -g] [<command>]\n");
        c.exit(129);
    }
    c.usage("git help [-a | -g] [<command>]");
}
