//! Smart HTTP CGI. Validate framing before handing a request to receive-pack.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const t = @import("transport.zig");
const net = @import("cmd_net.zig");
const pkt = @import("pktline.zig");
const refs = @import("refs.zig");
const Str = []const u8;
const eq = t.eq;
const starts = t.starts;
const fmt = t.fmt;
const cache = "Expires: Fri, 01 Jan 1980 00:00:00 GMT\r\nPragma: no-cache\r\nCache-Control: no-cache, max-age=0, must-revalidate\r\n";
const limit = 64 * 1024 * 1024;

fn status(c: *Ctx, code: Str) !void {
    try c.out.print("Status: {s}\r\n" ++ cache ++ "\r\n", .{code});
}
fn body(c: *Ctx) !Str {
    const enc = c.env.get("HTTP_CONTENT_ENCODING") orelse c.env.get("CONTENT_ENCODING") orelse "identity";
    const length = c.env.get("CONTENT_LENGTH") orelse "";
    const transfer = c.env.get("HTTP_TRANSFER_ENCODING") orelse "";
    var buf: [8192]u8 = undefined;
    var file = std.Io.File.stdin().readerStreaming(c.io, &buf);
    const r = &file.interface;
    var bytes: Str = undefined;
    if (transfer.len != 0) {
        if (length.len != 0 or !std.ascii.eqlIgnoreCase(transfer, "chunked")) return error.BadTransfer;
        var data: std.Io.Writer.Allocating = .init(c.gpa);
        while (true) {
            const line = try r.takeDelimiterInclusive('\n');
            const n = try std.fmt.parseInt(usize, std.mem.sliceTo(std.mem.trimEnd(u8, line, "\r\n"), ';'), 16);
            if (n > limit - data.written().len) return error.BodyTooLarge;
            if (n == 0) break;
            try r.streamExact(&data.writer, n);
            if (!eq(try r.take(2), "\r\n")) return error.BadTransfer;
        }
        while (!eq(try r.takeDelimiterInclusive('\n'), "\r\n")) {}
        bytes = data.written();
    } else if (length.len != 0) {
        const n = std.fmt.parseInt(usize, length, 10) catch return error.Bad_CONTENT_LENGTH;
        if (n > limit) return error.Bad_CONTENT_LENGTH;
        const data = try c.gpa.alloc(u8, n);
        try r.readSliceAll(data);
        bytes = data;
    } else bytes = try r.allocRemaining(c.gpa, .limited(limit));
    if (eq(enc, "identity")) return bytes;
    if (!eq(enc, "gzip") and !eq(enc, "x-gzip")) return error.BadEncoding;
    var input = std.Io.Reader.fixed(bytes);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var gzip = @import("vendor/flate/Decompress.zig").init(&input, .gzip, &window);
    const result = try gzip.reader.allocRemaining(c.gpa, .limited(limit));
    const meta = gzip.container_metadata.gzip;
    if (meta.count != result.len or meta.crc != std.hash.Crc32.hash(result)) return error.BadGzip;
    return result;
}

pub fn run(c: *Ctx) !void {
    const root = c.env.get("GIT_PROJECT_ROOT");
    const raw = c.env.get(if (root == null) "PATH_TRANSLATED" else "PATH_INFO") orelse return status(c, "404 Not Found");
    const path = if (root == null) blk: {
        if (std.mem.indexOf(u8, raw, "//")) |i| {
            if (!net.safe(raw[i + 1 ..])) {
                try c.err.print("fatal: '{s}': aliased\n", .{raw[i + 1 ..]});
                return status(c, "500 Internal Server Error");
            }
            break :blk fmt(c, "{s}{s}", .{ raw[0..i], raw[i + 1 ..] });
        }
        break :blk raw;
    } else raw;
    if (!net.safe(path)) return status(c, "404 Not Found");
    const method = c.env.get("REQUEST_METHOD") orelse "";
    const get = eq(method, "GET") or eq(method, "HEAD");
    if (!get and !eq(method, "POST")) return status(c, "405 Method Not Allowed");
    const suffix: Str = if (get) "/info/refs" else path[std.mem.lastIndexOfScalar(u8, path, '/').?..];
    if (!std.mem.endsWith(u8, path, suffix)) return status(c, "404 Not Found");
    const dir = path[0 .. path.len - suffix.len];
    var repo = net.repository(c, root orelse "", if (dir.len == 0) "/" else dir, &.{}) catch return status(c, "404 Not Found");
    defer repo.deinit();
    if (!c.env.contains("GIT_HTTP_EXPORT_ALL") and !net.exported(c, &repo)) return status(c, "404 Not Found");
    var service: Str = if (get) "" else suffix[1..];
    if (get) {
        var it = std.mem.tokenizeScalar(u8, c.env.get("QUERY_STRING") orelse "", '&');
        while (it.next()) |item| if (starts(item, "service=")) {
            service = item[8..];
        };
    }
    if (get) try c.out.writeAll(cache);
    const push = eq(service, "git-receive-pack");
    if (!push and !eq(service, "git-upload-pack")) return status(c, "403 Forbidden");
    const cfg = try refs.readConfig(&repo);
    const auth = (c.env.get("REMOTE_USER") orelse @as(Str, "")).len != 0;
    if (!refs.boolean(cfg.get("http", if (push) "receivepack" else "uploadpack"), !push or auth)) return status(c, "403 Forbidden");
    if (!get and !eq(c.env.get("CONTENT_TYPE") orelse "", fmt(c, "application/x-{s}-request", .{service}))) return status(c, "415 Unsupported Media Type");
    const proto = c.env.get("GIT_PROTOCOL") orelse c.env.get("HTTP_GIT_PROTOCOL") orelse "";
    const data = if (get) "" else body(c) catch |e| {
        try c.err.print("fatal: {t}\n", .{e});
        return status(c, "500 Internal Server Error");
    };
    if (!get) try c.out.writeAll(cache);
    try c.out.print("Content-Type: application/x-{s}-{s}\r\n\r\n", .{ service, if (get) @as(Str, "advertisement") else "result" });
    if (eq(method, "HEAD")) return;
    if (get and !starts(proto, "version=2")) {
        try pkt.write(c.out, fmt(c, "# service={s}\n", .{service}));
        try pkt.control(c.out, .flush);
    }
    var reader = std.Io.Reader.fixed(data);
    @import("cmd_transport.zig").serveRepo(c, &repo, &reader, push, proto, true, get) catch |e| try c.err.print("fatal: {t}\n", .{e});
}
