const std = @import("std");
const Str = []const u8;
const Writer = std.Io.Writer;
const flate = std.compress.flate;
const Crc = std.hash.Crc32;

pub fn compress(w: *Writer, data: Str, level: u8) !void {
    const opts = flate.Compress.Options;
    const levels = [_]opts{ opts.level_1, opts.level_2, opts.level_3, opts.level_4, opts.level_5, opts.level_6, opts.level_7, opts.level_8, opts.level_9 };
    var window: [flate.max_window_len]u8 = undefined;
    var z = try flate.Compress.init(w, &window, .raw, levels[level - 1]);
    try z.writer.writeAll(data);
    try z.finish();
}

pub fn gzip(w: *Writer, data: Str, level: u8) !void {
    try w.writeAll("\x1f\x8b\x08\x00\x00\x00\x00\x00");
    try w.writeByte(if (level == 9) 2 else if (level < 2) 4 else 0);
    try w.writeByte(3);
    if (level == 0) {
        var rest = data;
        while (rest.len > 0) {
            const n: u16 = @intCast(@min(65535, rest.len));
            try w.writeByte(@intFromBool(n == rest.len));
            try w.writeInt(u16, n, .little);
            try w.writeInt(u16, ~n, .little);
            try w.writeAll(rest[0..n]);
            rest = rest[n..];
        }
    } else try compress(w, data, level);
    try w.writeInt(u32, Crc.hash(data), .little);
    try w.writeInt(u32, @truncate(data.len), .little);
}

fn dosTime(secs: u64) u32 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @as(u32, @truncate(secs)) };
    const y = epoch.getEpochDay().calculateYearDay();
    const m = y.calculateMonthDay();
    const d = epoch.getDaySeconds();
    const date = (@as(u32, y.year) -% 1980) *% 512 +% @as(u32, m.month.numeric()) * 32 +% (m.day_index + 1);
    return (date << 16) | (@as(u32, d.getHoursIntoDay()) << 11) | (@as(u32, d.getMinutesIntoHour()) << 5) | (d.getSecondsIntoMinute() / 2);
}

pub const Zip = struct {
    w: *Writer,
    central: Writer.Allocating,
    count: u32 = 0,
    pos: u32 = 0,
    time: u64,
    level: u8,

    pub fn add(z: *Zip, path: Str, mode: u32, data: Str, text: bool) !void {
        const dir = mode == 0o40000;
        const sym = mode == 0o120000;
        const unix = sym or mode & 0o100 != 0;
        if (path.len > 65535 or data.len > std.math.maxInt(u32)) return error.EntryTooLarge;
        var tmp: Writer.Allocating = try .initCapacity(std.heap.smp_allocator, 256);
        defer tmp.deinit();
        if (!sym and z.level > 0 and data.len > 5) try compress(&tmp.writer, data, z.level);
        const deflated = tmp.written().len != 0 and tmp.written().len < data.len;
        const body = if (deflated) tmp.written() else data;
        const utf8 = (for (path) |b| {
            if (b >= 128) break true;
        } else false) and std.unicode.utf8ValidateSlice(path);
        const crc = Crc.hash(data);
        for ([_]*Writer{ z.w, &z.central.writer }, 0..) |w, i| {
            try w.writeInt(u32, if (i == 0) 0x04034b50 else 0x02014b50, .little);
            if (i == 1) try w.writeInt(u16, if (unix) 0x317 else 0, .little);
            try w.writeInt(u16, 10, .little);
            try w.writeInt(u16, if (utf8) 2048 else 0, .little);
            try w.writeInt(u16, if (deflated) 8 else 0, .little);
            try w.writeInt(u32, dosTime(z.time), .little);
            try w.writeInt(u32, crc, .little);
            try w.writeInt(u32, @intCast(body.len), .little);
            try w.writeInt(u32, @intCast(data.len), .little);
            try w.writeInt(u16, @intCast(path.len), .little);
            try w.writeInt(u16, 9, .little);
            if (i == 1) {
                try w.writeInt(u32, 0, .little);
                try w.writeInt(u16, @intFromBool(!dir and text), .little);
                try w.writeInt(u32, if (dir) 16 else if (sym) 0xa1ff0000 else if (unix) 0x81ed0000 else 0, .little);
                try w.writeInt(u32, z.pos, .little);
            }
            try w.writeAll(path);
            try w.writeAll("UT\x05\x00\x01");
            try w.writeInt(u32, @truncate(z.time), .little);
            if (i == 0) try w.writeAll(body);
        }
        z.pos = std.math.cast(u32, z.pos + 39 + path.len + body.len) orelse return error.ArchiveTooLarge;
        z.count += 1;
    }

    pub fn finish(z: *Zip, id: Str) !void {
        const w = z.w;
        const size = std.math.cast(u32, z.central.written().len) orelse return error.ArchiveTooLarge;
        try w.writeAll(z.central.written());
        if (z.count > 65535) {
            try w.writeInt(u32, 0x06064b50, .little);
            try w.writeInt(u64, 44, .little);
            try w.writeInt(u32, 45 << 16, .little);
            try w.writeInt(u64, 0, .little);
            for ([_]u64{ z.count, z.count, size, z.pos }) |n| try w.writeInt(u64, n, .little);
            try w.writeInt(u32, 0x07064b50, .little);
            try w.writeInt(u32, 0, .little);
            try w.writeInt(u64, @as(u64, z.pos) + size, .little);
            try w.writeInt(u32, 1, .little);
        }
        try w.writeInt(u32, 0x06054b50, .little);
        try w.writeInt(u32, 0, .little);
        for (0..2) |_| try w.writeInt(u16, @intCast(@min(65535, z.count)), .little);
        try w.writeInt(u32, size, .little);
        try w.writeInt(u32, z.pos, .little);
        try w.writeInt(u16, @intCast(id.len), .little);
        try w.writeAll(id);
    }
};
