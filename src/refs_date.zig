//! UTC calendar dates for reflog identities and selectors. Raw identities
//! continue to use commit.parseRawDate. Recorded offsets are kept for warnings.
const std = @import("std");
const epoch = std.time.epoch;
const Str = []const u8;
const months = [_]Str{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
const weekdays = [_]Str{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };

fn number(t: ?Str) !u16 {
    const s = t orelse return error.BadDate;
    for (s) |c| if (!std.ascii.isDigit(c)) return error.BadDate;
    return std.fmt.parseInt(u16, s, 10);
}

pub fn parse(input: Str) !u64 {
    var parts = std.mem.tokenizeAny(u8, input, " -T:");
    const first = parts.next() orelse return error.BadDate;
    var month: u16 = 0;
    for (months, 1..) |name, i| {
        if (std.ascii.eqlIgnoreCase(first, name)) month = @intCast(i);
    }
    var year: u16 = undefined;
    var day: u16 = undefined;
    if (month == 0) {
        year = try number(first);
        month = try number(parts.next());
        day = try number(parts.next());
    } else {
        day = try number(parts.next());
        year = try number(parts.next());
    }
    if (year < 1970 or year > 9999 or month < 1 or month > 12 or day < 1 or day > epoch.getDaysInMonth(year, @enumFromInt(month))) return error.BadDate;
    var days: u64 = day - 1;
    for (1970..year) |y| days += epoch.getDaysInYear(@intCast(y));
    for (1..month) |m| days += epoch.getDaysInMonth(year, @enumFromInt(m));
    const hours = try number(parts.next() orelse "0");
    const minutes = try number(parts.next() orelse "0");
    const seconds = try number(parts.next() orelse "0");
    if (parts.next() != null or hours > 23 or minutes > 59 or seconds > 59) return error.BadDate;
    return ((days * 24 + hours) * 60 + minutes) * 60 + seconds;
}

pub fn describe(gpa: std.mem.Allocator, secs: u64, zone: Str) !Str {
    if (zone.len != 5 or secs > 253402300799) return error.BadDate;
    const offset = try std.fmt.parseInt(i32, zone, 10);
    const local = @as(i64, @intCast(secs)) + @divTrunc(offset, 100) * 3600 + @rem(offset, 100) * 60;
    if (local < 0) return error.BadDate;
    const time: epoch.EpochSeconds = .{ .secs = @intCast(local) };
    const d = time.getEpochDay();
    const y = d.calculateYearDay();
    const m = y.calculateMonthDay();
    const t = time.getDaySeconds();
    return std.fmt.allocPrint(gpa, "{s}, {d} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} {s}", .{
        weekdays[d.day % 7], m.day_index + 1,        months[m.month.numeric() - 1], y.year,
        t.getHoursIntoDay(), t.getMinutesIntoHour(), t.getSecondsIntoMinute(),      zone,
    });
}
