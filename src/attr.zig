//! Attribute sources are cached per command and index view. Attribute names
//! retain discovery order for check-attr --all, independently of precedence.
const std = @import("std");
const mem = std.mem;
const ci = @import("cmd_index.zig");
const State = ci.State;
const Oid = @import("object.zig").Oid;
const refs = @import("refs.zig");
const Str = []const u8;
const eq = @import("worktree.zig").eq;
const starts = @import("worktree.zig").starts;
const Matcher = @import("ignore.zig").Matcher;
const Dir = std.Io.Dir;

pub const Value = union(enum) {
    unspecified,
    set,
    unset,
    value: Str,

    pub fn string(v: Value) Str {
        return if (v == .value) v.value else @tagName(v);
    }
    pub fn is(v: Value, str: Str) bool {
        return v == .value and eq(v.value, str);
    }
};
const Assignment = struct { name: Str, value: Value };
const Rule = struct { pattern: Str, anchored: bool, directory: bool, attrs: []const Assignment };
const Rules = []const Rule;
pub fn commonPath(r: *const @import("repo.zig").Repo) Str {
    return if (r.common) |common| common.path else r.path;
}

pub const View = enum { normal, cached, checkout };

pub fn valid(name: Str) bool {
    if (name.len == 0 or name[0] == '-') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

pub const Store = struct {
    view: View,
    source: ?Oid = null,
    names: std.StringArrayHashMapUnmanaged(void) = .empty,
    macros: std.StringHashMapUnmanaged([]const Assignment) = .empty,
    files: std.StringHashMapUnmanaged(Rules) = .empty,
    global: Rules = &.{},
    info: Rules = &.{},
    values: std.StringHashMapUnmanaged(Value) = .empty,
    pending: std.ArrayList(Assignment) = .empty,
    scratch: []bool = &.{},

    pub fn init(s: *State, view: View, source: ?Str) !*Store {
        const ctx = s.ctx;
        const a = ctx.gpa;
        const self = try a.create(Store);
        self.* = .{ .view = view };
        const explicit = source orelse ctx.env.get("GIT_ATTR_SOURCE");
        const bare = s.repo.common == null and ci.enabled(s.cfg.get("core", "bare"), false) and ctx.env.get("GIT_WORK_TREE") == null;
        if (view != .cached) {
            if (explicit orelse s.cfg.get("attr", "tree") orelse (if (bare) @as(?Str, "HEAD") else null)) |tree| {
                self.source = resolve(s, tree) catch null;
                if (self.source == null and source != null) return s.fatal("{s}: not a valid tree-ish source", .{tree});
                if (self.source == null and explicit != null) return s.fatal("bad --attr-source or GIT_ATTR_SOURCE", .{});
            }
            if (bare and self.source == null) self.view = .cached;
        }
        _ = try self.parse(s, "builtin", "[attr]binary -diff -merge -text", true);
        const xdg = ctx.env.get("XDG_CONFIG_HOME") orelse "";
        const home = ctx.env.get("HOME");
        var global = s.cfg.get("core", "attributesfile") orelse
            if (xdg.len != 0) try std.fs.path.join(a, &.{ xdg, "git/attributes" }) else if (home) |h| try std.fs.path.join(a, &.{ h, ".config/git/attributes" }) else "";
        if (starts(global, "~/") and home != null) global = try std.fs.path.join(a, &.{ home.?, global[2..] });
        if (global.len != 0) {
            const file = try std.fs.path.resolve(a, &.{ s.root, global });
            if (try disk(s, file, file, false)) |data| self.global = try self.parse(s, file, data, true);
        }
        _ = try self.local(s, "");
        const info = try std.fs.path.join(a, &.{ commonPath(s.repo), "info/attributes" });
        if (try disk(s, info, info, false)) |data| self.info = try self.parse(s, info, data, true);
        return self;
    }

    fn resolve(s: *State, name: Str) !Oid {
        return refs.peel(s.repo, try refs.resolve(s.repo, name, null), .tree);
    }

    fn disk(s: *State, name: Str, path: Str, local_file: bool) !?Str {
        const ctx = s.ctx;
        const st = Dir.cwd().statFile(ctx.io, path, .{ .follow_symlinks = !local_file }) catch return null;
        if (st.kind == .sym_link) try ctx.err.print("warning: unable to access '{s}': Too many levels of symbolic links\n", .{name});
        if (st.kind != .file) return null;
        if (st.size >= 100 * 1024 * 1024) {
            try ctx.err.print("warning: ignoring overly large gitattributes file '{s}'\n", .{name});
            return null;
        }
        return Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(100 * 1024 * 1024)) catch null;
    }

    fn blob(self: *Store, s: *State, name: Str) !?Str {
        const oid = if (self.source) |tree| refs.treePath(s.repo, tree, name) catch return null else blk: {
            const e = s.idx.find(name) orelse return null;
            if (e.stat.mode & 0o170000 != 0o100000) return null;
            break :blk e.oid;
        };
        const obj = s.repo.readObject(&oid) catch return null;
        if (obj.kind != .blob) return null;
        if (obj.data.len >= 100 * 1024 * 1024) {
            try s.ctx.err.print("warning: ignoring overly large gitattributes blob '{s}'\n", .{name});
            return null;
        }
        return obj.data;
    }

    fn local(self: *Store, s: *State, prefix: Str) !Rules {
        const a = s.ctx.gpa;
        if (self.files.get(prefix)) |rules| return rules;
        const name = try mem.concat(a, u8, &.{ prefix, ".gitattributes" });
        const data = if (self.source != null or self.view == .cached) try self.blob(s, name) else if (self.view == .checkout) try self.blob(s, name) orelse try disk(s, name, try s.workPath(name), true) else try disk(s, name, try s.workPath(name), true) orelse try self.blob(s, name);
        const rules: Rules = if (data) |bytes| try self.parse(s, name, bytes, prefix.len == 0) else &.{};
        try self.files.put(a, name[0..prefix.len], rules);
        return rules;
    }

    fn parse(self: *Store, s: *State, file: Str, data: Str, top: bool) !Rules {
        const a = s.ctx.gpa;
        const ws = " \t\r";
        var list: std.ArrayList(Rule) = .empty;
        var lines = mem.splitScalar(u8, if (starts(data, "\xef\xbb\xbf")) data[3..] else data, '\n');
        var n: usize = 0;
        next: while (lines.next()) |raw| {
            n += 1;
            if (raw.len >= 2048) {
                try s.ctx.err.print("warning: ignoring overly long attributes line {d}\n", .{n});
                continue;
            }
            const line = mem.trim(u8, mem.sliceTo(raw, 0), ws);
            if (line.len == 0 or line[0] == '#') continue;
            var end = mem.indexOfAny(u8, line, ws) orelse line.len;
            var pat = line[0..end];
            if (line[0] == '"') {
                var i: usize = 1;
                while (i < line.len) : (i += 1) {
                    if (line[i] == '\\') {
                        i += 1;
                        continue;
                    }
                    if (line[i] == '"') {
                        pat = ci.unquote(a, line[0 .. i + 1]) catch break;
                        end = i + 1;
                        break;
                    }
                }
            }
            const macro = starts(pat, "[attr]");
            if (macro) {
                if (!top) {
                    try s.ctx.err.print("{s} not allowed: {s}:{d}\n", .{ line, file, n });
                    continue;
                }
                pat = pat[6..];
                if (!valid(pat)) {
                    try s.ctx.err.print("{s} is not a valid attribute name: {s}:{d}\n", .{ pat, file, n });
                    continue;
                }
                try self.names.put(a, pat, {});
            } else if (starts(pat, "!")) {
                try s.ctx.err.writeAll("warning: Negative patterns are ignored in git attributes\nUse '\\!' for literal leading exclamation.\n");
                continue;
            }
            var items: std.ArrayList(Assignment) = .empty;
            var words = mem.tokenizeAny(u8, line[end..], ws);
            while (words.next()) |word| {
                const arg = if (word[0] == '-' or word[0] == '!') word[1..] else word;
                const name = mem.sliceTo(arg, '=');
                if (!valid(name)) {
                    try s.ctx.err.print("{s} is not a valid attribute name: {s}:{d}\n", .{ name, file, n });
                    continue :next;
                }
                const val: Value = switch (word[0]) {
                    '-' => .unset,
                    '!' => .unspecified,
                    else => if (arg.len > name.len) .{ .value = arg[name.len + 1 ..] } else .set,
                };
                try items.append(a, .{ .name = name, .value = val });
            }
            for (items.items) |item| try self.names.put(a, item.name, {});
            if (macro) {
                try self.macros.put(a, pat, items.items);
            } else if (pat.len != 0) {
                const dir = mem.endsWith(u8, pat, "/");
                if (dir) pat = pat[0 .. pat.len - 1];
                const anchored = mem.indexOfScalar(u8, pat, '/') != null;
                if (starts(pat, "/")) pat = pat[1..];
                try list.append(a, .{ .pattern = pat, .anchored = anchored, .directory = dir, .attrs = items.items });
            }
        }
        return list.items;
    }

    // Work backwards. Even an explicit !name blocks lower priority rules.
    // Expand a macro only when its winning assignment sets it. Marking the
    // name first breaks cycles without recursion or a depth limit.
    fn apply(self: *Store, m: *Matcher, rules: Rules, path: Str, dir: bool) !void {
        const a = m.s.ctx.gpa;
        var i = rules.len;
        while (i > 0) {
            i -= 1;
            const r = rules[i];
            if (r.directory and !dir) continue;
            if (!try m.glob(r.pattern, if (r.anchored) path else std.fs.path.basename(path))) continue;
            try self.pending.appendSlice(a, r.attrs);
            while (self.pending.pop()) |item| {
                const result = try self.values.getOrPut(a, item.name);
                if (result.found_existing) continue;
                result.value_ptr.* = item.value;
                if (item.value == .set) if (self.macros.get(item.name)) |more| try self.pending.appendSlice(a, more);
            }
        }
    }

    pub fn get(self: *const Store, name: Str) Value {
        return self.values.get(name) orelse .unspecified;
    }
};

/// The returned view lasts until the next lookup on this state.
pub fn lookup(s: *State, raw: Str) !*Store {
    if (s.attrs == null) s.attrs = try Store.init(s, .normal, null);
    const self = s.attrs.?;
    self.values.clearRetainingCapacity();
    const path = mem.trimEnd(u8, raw, "/");
    const dir = path.len < raw.len;
    var m = Matcher{ .s = s, .common = &.{}, .fold = ci.enabled(s.cfg.get("core", "ignorecase"), false), .scratch = self.scratch };
    defer self.scratch = m.scratch;
    try self.apply(&m, self.info, path, dir);
    // Load parents first to preserve attribute discovery order.
    for (path, 0..) |c, i| if (c == '/') {
        _ = try self.local(s, path[0 .. i + 1]);
    };
    var end = path.len;
    while (true) {
        const prefix = if (mem.lastIndexOfScalar(u8, path[0..end], '/')) |i| i + 1 else 0;
        try self.apply(&m, try self.local(s, path[0..prefix]), path[prefix..], dir);
        if (prefix == 0) break;
        end = prefix - 1;
    }
    try self.apply(&m, self.global, path, dir);
    return self;
}
