//! Git mailmap entries can replace the two identity fields independently.
const std = @import("std");
const mem = std.mem;
const Ctx = @import("main.zig").Ctx;
const repo = @import("repo.zig");
const refs = @import("refs.zig");
const Str = []const u8;
const Ident = @import("commit.zig").Ident;
const identity = @import("log.zig").identity;
const Entry = struct { email: Str, name: Str, canonical: Ident };
pub const Map = struct {
    entries: std.ArrayList(Entry) = .empty,
    fn parse(m: *Map, c: *Ctx, bytes: Str) !void {
        var lines = mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            const line = mem.trim(u8, raw, " \r\t");
            if (line.len == 0 or line[0] == '#') continue;
            var first = identity(line) catch continue;
            const old = identity(mem.trimStart(u8, first.date, " \t")) catch {
                if (first.name.len != 0 and first.email.len != 0) try m.entries.append(c.gpa, .{ .email = first.email, .name = "", .canonical = .{ .name = first.name, .email = "", .date = "" } });
                continue;
            };
            if (first.email.len == 0) continue;
            first.date = "";
            try m.entries.append(c.gpa, .{ .name = old.name, .email = old.email, .canonical = first });
        }
    }
    fn file(m: *Map, c: *Ctx, path: Str, local: bool) !void {
        const dir = std.Io.Dir.cwd();
        const st = dir.statFile(c.io, path, .{ .follow_symlinks = !local }) catch return;
        if (st.kind != .file) return;
        const bytes = dir.readFileAlloc(c.io, path, c.gpa, .limited(100 << 20)) catch return;
        try m.parse(c, bytes);
    }
    pub fn load(c: *Ctx, r: ?*const repo.Repo, cfg: *const @import("config.zig").Config) !Map {
        var m = Map{};
        const bare = refs.boolean(cfg.get("core", "bare"), false) and c.env.get("GIT_WORK_TREE") == null;
        const root = c.env.get("GIT_WORK_TREE") orelse if (r) |rr| rr.gitfile_root orelse std.fs.path.dirname(rr.path) orelse "." else ".";
        if (!bare) try m.file(c, try std.fs.path.join(c.gpa, &.{ root, ".mailmap" }), r != null);
        if (r) |rr| {
            if (cfg.get("mailmap", "blob") orelse if (bare) @as(?Str, "HEAD:.mailmap") else null) |name| {
                if (refs.resolve(rr, name, null)) |id| {
                    if (rr.readObject(&id)) |obj| {
                        if (obj.kind == .blob) try m.parse(c, obj.data) else try c.err.writeAll("error: mailmap is not a blob\n");
                    } else |_| {}
                } else |_| {}
            }
        }
        if (cfg.get("mailmap", "file")) |name| {
            const p = if (mem.startsWith(u8, name, "~/")) try std.fs.path.join(c.gpa, &.{ c.env.get("HOME") orelse ".", name[2..] }) else if (std.fs.path.isAbsolute(name)) name else try std.fs.path.join(c.gpa, &.{ if (bare) "." else root, name });
            try m.file(c, p, false);
        }
        return m;
    }
    pub fn discover(c: *Ctx) !Map {
        var failure: repo.OpenFailure = .{};
        var local = repo.open(c.io, c.gpa, c.env, &failure) catch return load(c, null, &try @import("cmd_config.zig").read(c, null));
        defer local.deinit();
        return load(c, &local, &try @import("cmd_config.zig").read(c, &local));
    }
    pub fn apply(m: Map, id: Ident) Ident {
        var result = id;
        var specific: ?Ident = null;
        for (m.entries.items) |entry| {
            if (!std.ascii.eqlIgnoreCase(entry.email, id.email)) continue;
            if (entry.name.len != 0) {
                if (std.ascii.eqlIgnoreCase(entry.name, id.name)) specific = entry.canonical;
                continue;
            }
            if (entry.canonical.name.len != 0) result.name = entry.canonical.name;
            if (entry.canonical.email.len != 0) result.email = entry.canonical.email;
        }
        if (specific) |s| {
            result.name = if (s.name.len == 0) id.name else s.name;
            result.email = if (s.email.len == 0) id.email else s.email;
        }
        return result;
    }
    fn contact(m: Map, c: *Ctx, line: Str) !void {
        const who = m.apply(identity(line) catch c.die("unable to parse contact: {s}", .{line}));
        if (who.name.len != 0) try c.out.print("{s} ", .{who.name});
        try c.out.print("<{s}>\n", .{who.email});
    }
};
pub fn check(c: *Ctx, args: []const [:0]const u8) !void {
    const m = try Map.discover(c);
    var stdin = false;
    var options = true;
    var count: usize = 0;
    for (args) |v| {
        if (options and mem.eql(u8, v, "--stdin")) stdin = true else if (options and mem.eql(u8, v, "--")) options = false else if (options and mem.startsWith(u8, v, "-")) c.usage("git check-mailmap [--stdin] <contact>...") else {
            try m.contact(c, v);
            count += 1;
        }
    }
    if (stdin) {
        const data = c.readStdin();
        var it = mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            if (line.len == 0 and it.index == null) break;
            try m.contact(c, line);
        }
    } else if (count == 0) c.die("no contacts specified", .{});
}
