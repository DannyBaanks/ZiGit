//! ZIP's legacy timestamp uses local wall time. The extended timestamp and
//! commit timestamps remain Unix seconds. TZif files supply historical offsets.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Str = []const u8;
const tr = @import("transport.zig");

pub fn offset(c: *Ctx, seconds: u64) i32 {
    const name = if (c.env.get("TZ")) |tz| std.mem.trimStart(u8, tz, ":") else null;
    const path = if (name) |zone| blk: {
        if (zone.len == 0 or tr.eq(zone, "UTC") or tr.eq(zone, "GMT") or
            std.mem.indexOf(u8, zone, "..") != null) return 0;
        const root = "/usr/share/zoneinfo/";
        if (tr.starts(zone, root)) break :blk zone;
        break :blk tr.fmt(c, root ++ "{s}", .{zone});
    } else @as(Str, "/etc/localtime");
    const data = std.Io.Dir.cwd().readFileAlloc(c.io, path, c.gpa, .limited(1 << 20)) catch return 0;
    var reader = std.Io.Reader.fixed(data);
    var zone = std.tz.Tz.parse(c.gpa, &reader) catch return 0;
    defer zone.deinit();
    var result = zone.timetypes[0].offset;
    for (zone.transitions) |t| {
        if (t.ts > seconds) break;
        result = t.timetype.offset;
    }
    return result;
}

pub fn now(c: *Ctx) Str {
    const t = @import("log_date.zig").now(c);
    const delta = offset(c, t);
    const minutes = @abs(delta) / 60;
    return tr.fmt(c, "{d} {c}{d:0>2}{d:0>2}", .{ t, @as(u8, if (delta < 0) '-' else '+'), minutes / 60, minutes % 60 });
}
