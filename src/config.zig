//! Minimal reader for git's config format: enough for core.* and extensions.*.
//! Subsections, includes, escapes and continuation lines arrive with F2.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Entry = struct {
    section: []const u8,
    key: []const u8,
    value: []const u8,
};

pub const Config = struct {
    entries: std.ArrayList(Entry),

    pub fn deinit(cfg: *Config, gpa: Allocator) void {
        cfg.entries.deinit(gpa);
    }

    /// Last value wins, as in git.
    pub fn get(cfg: *const Config, section: []const u8, key: []const u8) ?[]const u8 {
        var i = cfg.entries.items.len;
        while (i > 0) {
            i -= 1;
            const e = cfg.entries.items[i];
            if (std.ascii.eqlIgnoreCase(e.section, section) and std.ascii.eqlIgnoreCase(e.key, key)) return e.value;
        }
        return null;
    }
};

/// Entries borrow from `text`.
pub fn parse(gpa: Allocator, text: []const u8) Allocator.Error!Config {
    var cfg: Config = .{ .entries = .empty };
    errdefer cfg.deinit(gpa);
    var section: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, stripComment(raw), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse continue;
            section = std.mem.trim(u8, line[1..end], " \t");
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=');
        const key = std.mem.trim(u8, if (eq) |e| line[0..e] else line, " \t");
        var value: []const u8 = if (eq) |e| std.mem.trim(u8, line[e + 1 ..], " \t") else "true";
        if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = value[1 .. value.len - 1];
        try cfg.entries.append(gpa, .{ .section = section, .key = key, .value = value });
    }
    return cfg;
}

fn stripComment(line: []const u8) []const u8 {
    var in_quote = false;
    for (line, 0..) |c, i| switch (c) {
        '"' => in_quote = !in_quote,
        '#', ';' => if (!in_quote) return line[0..i],
        else => {},
    };
    return line;
}

test "reads core and extensions" {
    const gpa = std.testing.allocator;
    var cfg = try parse(gpa,
        \\[core]
        \\    repositoryformatversion = 1 ; comment
        \\    bare
        \\[Extensions]
        \\    objectFormat = sha256
        \\
    );
    defer cfg.deinit(gpa);
    try std.testing.expectEqualStrings("1", cfg.get("core", "repositoryformatversion").?);
    try std.testing.expectEqualStrings("true", cfg.get("core", "bare").?);
    try std.testing.expectEqualStrings("sha256", cfg.get("extensions", "objectformat").?);
}
