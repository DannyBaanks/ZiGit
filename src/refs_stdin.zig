//! Streaming update-ref protocol. A successful prepare keeps the locks until
//! commit/abort, even if the caller is waiting for a response on a pipe.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const refs = @import("refs.zig");
const Oid = @import("object.zig").Oid;
const Str = []const u8;
const mem = std.mem;

const Command = enum { update, create, delete, verify, option, start, prepare, commit, abort };
const Input = struct {
    ctx: *Ctx,
    reader: *std.Io.Reader,
    tx: *refs.Transaction,
    nul: bool,
    rest: Str = "",

    fn fail(in: *Input, comptime fmt: Str, args: anytype) error{InvalidInput} {
        in.tx.detail = in.tx.store.fmt(fmt, args);
        return error.InvalidInput;
    }

    fn record(in: *Input) !?Str {
        const data = try in.reader.takeDelimiter(if (in.nul) 0 else '\n') orelse return null;
        return try in.ctx.gpa.dupe(u8, data);
    }

    fn field(in: *Input) !Str {
        const text = in.rest;
        if (text.len == 0 or text[0] != '"') {
            const end = mem.indexOfAny(u8, text, " \t\r\n") orelse text.len;
            in.rest = text[end..];
            return text[0..end];
        }
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        while (i < text.len) : (i += 1) {
            var c = text[i];
            if (c == '"') {
                in.rest = text[i + 1 ..];
                if (in.rest.len != 0 and in.rest[0] != ' ') return in.fail("unexpected character after quoted argument: {s}", .{text});
                return out.items;
            }
            if (c == '\\') {
                i += 1;
                if (i == text.len) break;
                c = switch (text[i]) {
                    '"', '\\' => text[i],
                    't' => '\t',
                    'n' => '\n',
                    'r' => '\r',
                    'b' => 8,
                    'a' => 7,
                    'f' => 12,
                    'v' => 11,
                    '0'...'3' => blk: {
                        if (i + 3 > text.len) break;
                        const byte = std.fmt.parseInt(u8, text[i .. i + 3], 8) catch break;
                        i += 2;
                        break :blk byte;
                    },
                    else => break,
                };
            }
            try out.append(in.ctx.gpa, c);
        }
        return in.fail("badly quoted argument: {s}", .{text});
    }

    fn value(in: *Input, cmd: Command, name: Str, old: bool) !?Oid {
        const label: Str = if (old) "oldvalue" else "newvalue";
        const arg = if (in.nul) blk: {
            const item = try in.record() orelse return in.fail("{t} {s}: unexpected end of input when reading <{s}>", .{ cmd, name, label });
            if (item.len == 0) {
                if (old) return null;
                if (cmd == .create) return in.fail("create {s}: missing <newvalue>", .{name});
                try in.ctx.err.print("warning: {t} {s}: missing <newvalue>, treating as zero\n", .{ cmd, name });
            }
            break :blk item;
        } else blk: {
            if (in.rest.len == 0 or in.rest[0] != ' ') {
                if (old) return null;
                return in.fail("{t} {s}: missing <newvalue>", .{ cmd, name });
            }
            in.rest = in.rest[1..];
            break :blk try in.field();
        };
        const r = in.tx.store.repo;
        if (arg.len == 0) return Oid{ .algo = r.algo };
        return refs.resolve(r, arg, in.ctx.err) catch in.fail("{t} {s}: invalid <{s}>: {s}", .{ cmd, name, label, arg });
    }

    fn parse(in: *Input, cmd: Command, direct: bool) !refs.Update {
        const name = if (in.nul) in.rest else try in.field();
        if (name.len == 0) return in.fail("{t}: missing <ref>", .{cmd});
        if (!refs.valid(name, true, false)) return in.fail("invalid ref format: {s}", .{name});
        const zero: Oid = .{ .algo = in.tx.store.repo.algo };
        var u: refs.Update = .{ .name = name, .no_deref = direct };
        if (cmd == .create or cmd == .update) u.new = try in.value(cmd, name, false);
        if (cmd != .create) u.old = try in.value(cmd, name, true);
        switch (cmd) {
            .create => {
                if (u.new.?.eql(zero)) return in.fail("create {s}: zero <newvalue>", .{name});
                u.old = zero;
            },
            .verify => if (u.old == null) {
                u.old = zero;
            },
            .delete => {
                if (u.old != null and u.old.?.eql(zero)) return in.fail("delete {s}: zero <oldvalue>", .{name});
                u.new = zero;
            },
            .update => {},
            else => unreachable,
        }
        if (!in.nul and in.rest.len != 0) return in.fail("{t} {s}: extra input: {s}", .{ cmd, name, in.rest });
        return u;
    }
};

pub fn run(ctx: *Ctx, tx: *refs.Transaction, nul: bool, direct: bool) !void {
    const initial = tx.*;
    defer tx.deinit();
    var buf: [65536]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(ctx.io, &buf);
    var in: Input = .{ .ctx = ctx, .reader = &stdin.interface, .nul = nul, .tx = tx };
    var updates: std.ArrayList(refs.Update) = .empty;
    var explicit = false;
    var prepared = false;
    var closed = false;
    var next_direct = direct;
    while (try in.record()) |line| {
        if (line.len == 0) return in.fail("empty command in input", .{});
        if (std.ascii.isWhitespace(line[0])) return in.fail("whitespace before command: {s}", .{line});
        const sp = mem.indexOfScalar(u8, line, ' ') orelse line.len;
        const cmd = std.meta.stringToEnum(Command, line[0..sp]) orelse return in.fail("unknown command: {s}", .{line});
        if (closed and cmd != .start) return in.fail("transaction is closed", .{});
        if (prepared and cmd != .commit and cmd != .abort) return in.fail("prepared transactions can only be closed", .{});
        const command_only = cmd == .start or cmd == .prepare or cmd == .commit or cmd == .abort;
        if (command_only != (sp == line.len)) return in.fail("unknown command: {s}", .{line});
        in.rest = if (sp == line.len) "" else line[sp + 1 ..];
        switch (cmd) {
            .start => {
                if (explicit) return in.fail("cannot restart ongoing transaction", .{});
                explicit = true;
                closed = false;
            },
            .prepare => {
                try tx.prepare(updates.items);
                prepared = true;
            },
            .commit, .abort => {
                if (cmd == .commit) {
                    if (!prepared) try tx.prepare(updates.items);
                    try tx.commit();
                }
                tx.aborted = cmd == .abort;
                tx.deinit();
                tx.* = initial;
                updates.clearRetainingCapacity();
                explicit = false;
                prepared = false;
                closed = true;
            },
            .option => {
                if (!mem.eql(u8, in.rest, "no-deref")) return in.fail("option unknown: {s}", .{in.rest});
                next_direct = true;
                continue;
            },
            else => {
                try updates.append(ctx.gpa, try in.parse(cmd, next_direct));
                next_direct = direct;
                continue;
            },
        }
        try ctx.out.print("{t}: ok\n", .{cmd});
        try ctx.out.flush();
    }
    if (!closed and !explicit) {
        if (!prepared) try tx.prepare(updates.items);
        try tx.commit();
    }
}
