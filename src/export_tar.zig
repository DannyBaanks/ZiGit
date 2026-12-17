//! Git's ustar layout, with POSIX extended records for names and timestamps.
const std = @import("std");
const Str = []const u8;
const Writer = std.Io.Writer;
const fmt = std.fmt.allocPrint;

fn octal(field: []u8, n: u64) !void {
    var x = n;
    var i = field.len - 1;
    while (i > 0) {
        i -= 1;
        field[i] = '0' + @as(u8, @truncate(x & 7));
        x >>= 3;
    }
    if (x != 0) return error.FieldOverflow;
}

fn pax(w: *Writer, key: Str, value: Str) !void {
    const base = key.len + value.len + 3;
    var len = base;
    while (true) {
        const next = base + std.fmt.count("{d}", .{len});
        if (next == len) break;
        len = next;
    }
    try w.print("{d} {s}={s}\n", .{ len, key, value });
}

const max_time = 0o77777777777;
pub const Tar = struct {
    a: std.mem.Allocator,
    w: *Writer,
    mask: u32,
    time: u64,
    pos: usize = 0,

    fn record(t: *Tar, name: Str, prefix: Str, mode: u32, kind: u8, link: Str, data: Str) !void {
        var h = [_]u8{0} ** 512;
        @memcpy(h[0..name.len], name);
        @memcpy(h[345..][0..prefix.len], prefix);
        try octal(h[100..108], mode);
        for ([_]usize{ 108, 116, 329, 337 }) |i| try octal(h[i..][0..8], 0);
        try octal(h[124..136], data.len);
        try octal(h[136..148], @min(t.time, max_time));
        @memset(h[148..156], ' ');
        h[156] = kind;
        @memcpy(h[157..][0..link.len], link);
        @memcpy(h[257..269], "ustar\x0000root");
        @memcpy(h[297..301], "root");
        var sum: u32 = 0;
        for (h) |c| sum += c;
        h[155] = 0;
        try octal(h[148..156], sum);
        try t.w.writeAll(&h);
        try t.w.writeAll(data);
        const padded = std.mem.alignForward(usize, data.len, 512);
        try t.w.splatByteAll(0, padded - data.len);
        t.pos += 512 + padded;
    }

    pub fn start(t: *Tar, id: Str) !void {
        var global: Writer.Allocating = .init(t.a);
        if (id.len > 0) try pax(&global.writer, "comment", id);
        if (t.time > max_time) try pax(&global.writer, "mtime", try fmt(t.a, "{d}", .{t.time}));
        if (global.written().len > 0) try t.record("pax_global_header", "", 0o666, 'g', "", global.written());
    }

    pub fn add(t: *Tar, path: Str, id: Str, mode: u32, bytes: Str) !void {
        const dir = mode == 0o40000;
        const sym = mode == 0o120000;
        var name = path;
        var prefix: Str = "";
        var link: Str = if (sym) bytes else "";
        var extra: Writer.Allocating = .init(t.a);
        if (name.len > 100) {
            const split = std.mem.lastIndexOfScalar(u8, name[0..@min(156, name.len - 1)], '/') orelse 0;
            if (split > 0 and name.len - split - 1 <= 100) {
                prefix = name[0..split];
                name = name[split + 1 ..];
            } else {
                try pax(&extra.writer, "path", name);
                name = try fmt(t.a, "{s}.data", .{id});
            }
        }
        if (link.len > 100) {
            try pax(&extra.writer, "linkpath", link);
            link = try fmt(t.a, "see {s}.paxheader", .{id});
        }
        if (extra.written().len > 0) try t.record(try fmt(t.a, "{s}.paxheader", .{id}), "", 0o666, 'x', "", extra.written());
        const bits: u32 = if (dir or mode & 0o100 != 0) 0o777 else 0o666;
        try t.record(name, prefix, if (sym) 0o777 else bits & ~t.mask, if (dir) '5' else if (sym) '2' else '0', link, if (sym) "" else bytes);
    }

    pub fn finish(t: *Tar) !void {
        const block = 10240;
        try t.w.splatByteAll(0, ((t.pos + 1024 + block - 1) / block) * block - t.pos);
    }
};
