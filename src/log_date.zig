//! Formatting is in the recorded timezone, independent of the host locale.
const std = @import("std");
const epoch = std.time.epoch;
const Str = []const u8;
const Ctx = @import("main.zig").Ctx;
const fmt = std.fmt.allocPrint;
const months = [_]Str{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
const days = [_]Str{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };

pub const Mode = enum { default, iso, @"iso-strict", raw, unix, short, rfc, relative };

pub fn now(ctx: *Ctx) u64 {
    return @intCast(@divFloor(std.Io.Clock.now(.real, ctx.io).nanoseconds, std.time.ns_per_s));
}

pub fn offset(zone: Str) !i64 {
    if (zone.len != 5 or (zone[0] != '-' and zone[0] != '+')) return error.BadDate;
    const n = try std.fmt.parseInt(i32, zone, 10);
    return @divTrunc(n, 100) * 3600 + @rem(n, 100) * 60;
}

pub fn format(ctx: *Ctx, raw: Str, mode: Mode) !Str {
    const a = ctx.gpa;
    if (mode == .raw) return raw;
    const sp = std.mem.indexOfScalar(u8, raw, ' ') orelse return error.BadDate;
    if (mode == .unix) return raw[0..sp];
    const secs = try std.fmt.parseInt(u64, raw[0..sp], 10);
    if (mode == .relative) return relative(a, secs, now(ctx));
    const zone = raw[sp + 1 ..];
    if (secs > 253402300799) return error.BadDate;
    const local = @as(i64, @intCast(secs)) + try offset(zone);
    // Shift pre-epoch local times by one complete Gregorian cycle.
    const time: epoch.EpochSeconds = .{ .secs = @intCast(if (local < 0) local + 146097 * 86400 else local) };
    const d = time.getEpochDay();
    const y = d.calculateYearDay();
    const year = y.year - @as(u16, if (local < 0) 400 else 0);
    const m = y.calculateMonthDay();
    const t = time.getDaySeconds();
    const day = m.day_index + 1;
    const hms = try fmt(a, "{d:0>2}:{d:0>2}:{d:0>2}", .{ t.getHoursIntoDay(), t.getMinutesIntoHour(), t.getSecondsIntoMinute() });
    const month = m.month.numeric();
    if (mode == .default) return fmt(a, "{s} {s} {d} {s} {d} {s}", .{ days[d.day % 7], months[month - 1], day, hms, year, zone });
    if (mode == .rfc) return fmt(a, "{s}, {d} {s} {d} {s} {s}", .{ days[d.day % 7], day, months[month - 1], year, hms, zone });
    const date = try fmt(a, "{d}-{d:0>2}-{d:0>2}", .{ year, month, day });
    if (mode == .short) return date;
    if (mode == .iso) return fmt(a, "{s} {s} {s}", .{ date, hms, zone });
    return fmt(a, "{s}T{s}{s}:{s}", .{ date, hms, zone[0..3], zone[3..] });
}

fn unit(a: std.mem.Allocator, n: u64, label: Str) !Str {
    return fmt(a, "{d} {s}{s}", .{ n, label, if (n == 1) @as(Str, "") else "s" });
}
pub fn relative(a: std.mem.Allocator, secs: u64, current: u64) !Str {
    if (secs > current) return "in the future";
    var n = current - secs;
    const text = blk: {
        if (n < 90) break :blk try unit(a, n, "second");
        n = (n + 30) / 60;
        if (n < 90) break :blk try unit(a, n, "minute");
        n = (n + 30) / 60;
        if (n < 36) break :blk try unit(a, n, "hour");
        n = (n + 12) / 24;
        if (n < 14) break :blk try unit(a, n, "day");
        if (n < 70) break :blk try unit(a, (n + 3) / 7, "week");
        if (n < 365) break :blk try unit(a, (n + 15) / 30, "month");
        if (n < 1825) {
            const count = (n * 12 + 182) / 365;
            const years = try unit(a, count / 12, "year");
            if (count % 12 == 0) break :blk years;
            break :blk try fmt(a, "{s}, {s}", .{ years, try unit(a, count % 12, "month") });
        }
        break :blk try unit(a, (n + 183) / 365, "year");
    };
    return fmt(a, "{s} ago", .{text});
}
