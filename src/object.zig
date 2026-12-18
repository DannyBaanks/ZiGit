//! Loose object format: zlib( "<type> <size>\0" ++ payload ), named by the hash of the inflated bytes.
const std = @import("std");
const flate = std.compress.flate;
/// Patched copy of std's inflater: see the header of src/vendor/flate/Decompress.zig.
const Decompress = @import("vendor/flate/Decompress.zig");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    blob,
    tree,
    commit,
    tag,

    pub fn parse(name: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, name);
    }
};

pub const Algo = enum {
    sha1,
    sha256,

    pub fn len(algo: Algo) usize {
        return switch (algo) {
            .sha1 => 20,
            .sha256 => 32,
        };
    }

    pub fn hexLen(algo: Algo) usize {
        return algo.len() * 2;
    }
};

pub const Oid = struct {
    algo: Algo,
    raw: [32]u8 = @splat(0),

    pub fn bytes(oid: *const Oid) []const u8 {
        return oid.raw[0..oid.algo.len()];
    }

    pub fn fromBytes(algo: Algo, src: []const u8) Oid {
        var oid: Oid = .{ .algo = algo };
        @memcpy(oid.raw[0..algo.len()], src[0..algo.len()]);
        return oid;
    }

    pub fn parseHex(algo: Algo, text: []const u8) error{InvalidOid}!Oid {
        if (text.len != algo.hexLen()) return error.InvalidOid;
        var oid: Oid = .{ .algo = algo };
        for (text) |c| if (!isLowerHex(c)) return error.InvalidOid;
        _ = std.fmt.hexToBytes(oid.raw[0..algo.len()], text) catch return error.InvalidOid;
        return oid;
    }

    /// Lower-case hex, as git prints and names files.
    pub fn hex(oid: *const Oid, buf: *[64]u8) []const u8 {
        const charset = "0123456789abcdef";
        for (oid.bytes(), 0..) |b, i| {
            buf[i * 2] = charset[b >> 4];
            buf[i * 2 + 1] = charset[b & 0xf];
        }
        return buf[0..oid.algo.hexLen()];
    }

    pub fn eql(a: Oid, b: Oid) bool {
        return a.algo == b.algo and std.mem.eql(u8, a.bytes(), b.bytes());
    }
};

pub fn isLowerHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
}

pub const max_header_len = 32;

pub fn header(buf: *[max_header_len]u8, kind: Kind, size: usize) []const u8 {
    return std.fmt.bufPrint(buf, "{s} {d}\x00", .{ @tagName(kind), size }) catch unreachable;
}

pub fn hash(algo: Algo, kind: Kind, payload: []const u8) Oid {
    var hdr_buf: [max_header_len]u8 = undefined;
    return hashWithHeader(algo, header(&hdr_buf, kind, payload.len), payload);
}

pub fn hashWithHeader(algo: Algo, hdr: []const u8, payload: []const u8) Oid {
    var oid: Oid = .{ .algo = algo };
    switch (algo) {
        .sha1 => {
            var h = std.crypto.hash.Sha1.init(.{});
            h.update(hdr);
            h.update(payload);
            h.final(oid.raw[0..20]);
        },
        .sha256 => {
            var h = std.crypto.hash.sha2.Sha256.init(.{});
            h.update(hdr);
            h.update(payload);
            h.final(oid.raw[0..32]);
        },
    }
    return oid;
}

/// Caller owns the returned zlib stream.
pub fn deflate(gpa: Allocator, kind: Kind, payload: []const u8) ![]u8 {
    var hdr_buf: [max_header_len]u8 = undefined;
    return deflateWithHeader(gpa, header(&hdr_buf, kind, payload.len), payload);
}

pub fn deflateWithHeader(gpa: Allocator, hdr: []const u8, payload: []const u8) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(gpa, payload.len / 2 + 64);
    errdefer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);

    var c = try flate.Compress.init(&out.writer, window, .zlib, .default);
    try c.writer.writeAll(hdr);
    try c.writer.writeAll(payload);
    try c.finish();
    return out.toOwnedSlice();
}

pub const Object = struct {
    kind: Kind,
    data: []u8,

    pub fn deinit(obj: Object, gpa: Allocator) void {
        gpa.free(obj.data);
    }
};

pub const DecodeError = error{
    CorruptZlib,
    BadHeader,
    UnknownType,
    HeaderTooLong,
    SizeMismatch,
    /// Bytes after the end of the zlib stream (git: "garbage at end of loose object").
    TrailingGarbage,
    OutOfMemory,
};

pub const Header = struct {
    kind: Kind,
    size: usize,
};

/// Inflates only as far as the header, like git's `cat-file -t/-s`: corruption past the
/// header is not seen, and the content is not checked against the object's name.
///
/// git (unpack_loose_header) asks zlib for at most 32 bytes of output and fails on any zlib
/// error met while producing them; the header must end (NUL) within those bytes. The inflater
/// runs in direct mode so that it stops at the same point instead of filling a whole window.
pub fn inflateHeader(gpa: Allocator, compressed: []const u8) DecodeError!Header {
    var src: std.Io.Reader = .fixed(compressed);
    const out_buf = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(out_buf);
    var out: std.Io.Writer = .fixed(out_buf);
    var d: Decompress = .init(&src, .zlib, &.{});
    // Each round either writes a byte, consumes input or ends: the guard only stops a
    // stream that would make no progress (none is known, the fuzzer checks for hangs).
    var rounds: usize = 0;
    var overshot = false; // a match that straddles the window was finished: the decoder is past zlib
    while (out.end < max_header_len) : (rounds += 1) {
        if (rounds > compressed.len + 64) return error.CorruptZlib;
        // The inflater never splits a back-reference: when one is longer than the space
        // asked for it returns 0. zlib would copy part of it; letting the match finish
        // (at most 258 bytes) decodes no more input than zlib does.
        const want = max_header_len - out.end;
        const n = d.reader.stream(&out, .limited(want)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => if (truncated(&d)) break else return error.CorruptZlib,
            error.WriteFailed => unreachable, // the buffer is a full window, far above 32 + 258
        };
        // That call can decode past the match: zlib stops once its buffer is full, so
        // an error found after the header length never reaches git.
        if (n == 0) overshot = true;
        if (n == 0) _ = d.reader.stream(&out, .limited(258)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => if (truncated(&d) or out.end >= max_header_len) break else return error.CorruptZlib,
            error.WriteFailed => unreachable,
        };
    }
    // zlib's inflate, once its 32 bytes are full, still decodes the next symbol and, for a match,
    // its distance code: an invalid one is an error git reports (found by the 10M fuzz run).
    // (Not after a straddling match: zlib copies part of it and stops.)
    if (!overshot and out.end >= max_header_len and d.state != .end)
        d.checkNextSymbol() catch |err| if (err != error.EndOfStream) return error.CorruptZlib;
    const got = out.buffered();
    // zlib verifies the checksum when it reaches the end of the stream within the bytes asked for.
    if (d.state == .end and got.len <= max_header_len and std.hash.Adler32.hash(got) != d.container_metadata.zlib.adler) return error.CorruptZlib;
    const nul = std.mem.indexOfScalar(u8, got[0..@min(got.len, max_header_len)], 0) orelse
        return if (got.len >= max_header_len) error.HeaderTooLong else error.BadHeader;
    return parseHeader(got[0..nul]);
}

/// The input ran out mid-stream. git makes one inflate call for the header: running out of
/// input after some output is Z_OK there, so only a missing NUL (checked next) fails it.
fn truncated(d: *const Decompress) bool {
    return d.err != null and d.err.? == error.EndOfStream;
}

fn parseHeader(hdr: []const u8) DecodeError!Header {
    const sp = std.mem.indexOfScalar(u8, hdr, ' ') orelse return error.BadHeader;
    const kind = Kind.parse(hdr[0..sp]) orelse return error.UnknownType;
    const size = parseSize(hdr[sp + 1 ..]) orelse return error.BadHeader;
    return .{ .kind = kind, .size = size };
}

pub fn readHeader(d: *Decompress) DecodeError!Header {
    var hdr_buf: [max_header_len]u8 = undefined;
    var hdr_len: usize = 0;
    while (hdr_len < hdr_buf.len) {
        const b = d.reader.takeByte() catch |err| return mapReadError(err, d);
        if (b == 0) return parseHeader(hdr_buf[0..hdr_len]);
        hdr_buf[hdr_len] = b;
        hdr_len += 1;
    }
    return error.HeaderTooLong;
}

/// Inflates and checks the header against the payload length, and that nothing follows the
/// zlib stream. Caller owns `data`.
pub fn inflate(gpa: Allocator, compressed: []const u8) DecodeError!Object {
    var src: std.Io.Reader = .fixed(compressed);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var d: Decompress = .init(&src, .zlib, window);
    const hdr = try readHeader(&d);

    // The header is untrusted: never allocate what it claims up front (a 30-byte
    // file declaring a huge size must not reserve that much). Grow while inflating
    // and stop one byte past the declared size.
    const limit: std.Io.Limit = if (std.math.add(usize, hdr.size, 1)) |l| .limited(l) else |_| .unlimited;
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    d.reader.appendRemaining(gpa, &list, limit) catch |err| return switch (err) {
        error.StreamTooLong => error.SizeMismatch,
        error.OutOfMemory => error.OutOfMemory,
        error.ReadFailed => error.CorruptZlib,
    };
    if (list.items.len != hdr.size) return error.SizeMismatch;
    // std's inflater reads the zlib trailer but does not check it. The header is canonical once
    // parsed (no leading zeros, one space), so it can be rebuilt for the checksum.
    var hdr_buf: [max_header_len]u8 = undefined;
    var adler: std.hash.Adler32 = .{};
    adler.update(header(&hdr_buf, hdr.kind, hdr.size));
    adler.update(list.items);
    if (adler.adler != d.container_metadata.zlib.adler) return error.CorruptZlib;
    // The inflater stops at the zlib trailer; anything left in the file is garbage.
    if (src.bufferedLen() != 0) return error.TrailingGarbage;
    return .{ .kind = hdr.kind, .data = try list.toOwnedSlice(gpa) };
}

fn mapReadError(err: anyerror, d: *Decompress) DecodeError {
    if (err == error.EndOfStream) return error.BadHeader;
    _ = d;
    return error.CorruptZlib;
}

fn parseSize(s: []const u8) ?usize {
    if (s.len == 0 or (s.len > 1 and s[0] == '0')) return null;
    for (s) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(usize, s, 10) catch null;
}

const testing = std.testing;

test "empty blob ids match git" {
    var buf: [64]u8 = undefined;
    const sha1 = hash(.sha1, .blob, "");
    try testing.expectEqualStrings("e69de29bb2d1d6434b8b29ae775ad8c2e48c5391", sha1.hex(&buf));
    const sha256 = hash(.sha256, .blob, "");
    try testing.expectEqualStrings("473a0f4c3be8a93681a267e3b1e9a7dcda1185436fe141f7749120a303721813", sha256.hex(&buf));
    const tree = hash(.sha1, .tree, "");
    try testing.expectEqualStrings("4b825dc642cb6eb9a060e54bf8d69288fbee4904", tree.hex(&buf));
}

test "deflate then inflate round-trips" {
    const gpa = testing.allocator;
    const payload = "hello\x00world\n" ** 1000;
    const z = try deflate(gpa, .blob, payload);
    defer gpa.free(z);
    const obj = try inflate(gpa, z);
    defer obj.deinit(gpa);
    try testing.expectEqual(Kind.blob, obj.kind);
    try testing.expectEqualStrings(payload, obj.data);
}

test "inflate rejects garbage, truncation and wrong size" {
    const gpa = testing.allocator;
    try testing.expectError(error.CorruptZlib, inflate(gpa, "not zlib at all"));
    const z = try deflate(gpa, .blob, "abc");
    defer gpa.free(z);
    try testing.expectError(error.CorruptZlib, inflate(gpa, z[0 .. z.len - 6]));

    const lying = try deflateRaw(gpa, "blob 5\x00abc");
    defer gpa.free(lying);
    try testing.expectError(error.SizeMismatch, inflate(gpa, lying));
    var trailing: std.ArrayList(u8) = .empty;
    defer trailing.deinit(gpa);
    try trailing.appendSlice(gpa, z);
    try trailing.append(gpa, 0);
    try testing.expectError(error.TrailingGarbage, inflate(gpa, trailing.items));
    // A wrong adler32 trailer: std's inflater does not check it, inflate must.
    trailing.items[z.len - 1] ^= 1;
    try testing.expectError(error.CorruptZlib, inflate(gpa, trailing.items[0..z.len]));
    try testing.expectError(error.CorruptZlib, inflateHeader(gpa, trailing.items[0..z.len]));
    // A zlib header that fails FCHECK (patched in the vendored inflater).
    trailing.items[z.len - 1] ^= 1;
    trailing.items[1] ^= 1;
    try testing.expectError(error.CorruptZlib, inflateHeader(gpa, trailing.items[0..z.len]));
    trailing.items[1] ^= 1;
    // A stream cut well past the header still yields the header, as in git.
    var noise: [4000]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(1);
    prng.random().bytes(&noise);
    const big = try deflate(gpa, .blob, &noise);
    defer gpa.free(big);
    try testing.expectEqual(Header{ .kind = .blob, .size = noise.len }, try inflateHeader(gpa, big[0 .. big.len / 2]));
    try testing.expectError(error.CorruptZlib, inflate(gpa, big[0 .. big.len / 2]));
    const long = try deflateRaw(gpa, "blob 1\x00abc");
    defer gpa.free(long);
    try testing.expectError(error.SizeMismatch, inflate(gpa, long));
    const bad = try deflateRaw(gpa, "blub 3\x00abc");
    defer gpa.free(bad);
    try testing.expectError(error.UnknownType, inflate(gpa, bad));
    const lead0 = try deflateRaw(gpa, "blob 03\x00abc");
    defer gpa.free(lead0);
    try testing.expectError(error.BadHeader, inflate(gpa, lead0));
}

fn deflateRaw(gpa: Allocator, bytes: []const u8) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(gpa, 64);
    errdefer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var c = try flate.Compress.init(&out.writer, window, .zlib, .default);
    try c.writer.writeAll(bytes);
    try c.finish();
    return out.toOwnedSlice();
}

test "hex round trip and rejection" {
    const oid = try Oid.parseHex(.sha1, "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391");
    try testing.expect(oid.eql(hash(.sha1, .blob, "")));
    try testing.expectError(error.InvalidOid, Oid.parseHex(.sha1, "E69DE29BB2D1D6434B8B29AE775AD8C2E48C5391"));
    try testing.expectError(error.InvalidOid, Oid.parseHex(.sha1, "e69de2"));
}

// Regression (10M fuzz run, seed 10): zlib decodes the next symbol once its 32-byte header buffer
// is full, so an invalid distance code right there is an error for git; a match that straddles the
// end of the window is only partly copied and what follows is never decoded.
fn hexBytes(comptime hex: []const u8) [hex.len / 2]u8 {
    var out: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch unreachable;
    return out;
}

test "inflateHeader: invalid distance code at the 32-byte boundary is corrupt (as git)" {
    const obj = hexBytes(
        "78012b294a4d55303436603034303033315140617836f7d1ec4d17af397b776b" ++
        "ae2b8fba71e8494ff044a864466a4e4ebe5e494509c33946335566ee15b757b2" ++
        "7d0f9b563f6fcee2296e5e4045e6a6a60a45a5797ac5190c377a4b39b29fbc8c" ++
        "d5bb7577e9123339bb9417c1fa260640a0505c9ac4308fab52ade3c089eb7206" ++
        "a696f7cae7e55d5ff2b20f00bd48382f"
    );
    try std.testing.expectError(error.CorruptZlib, inflateHeader(std.testing.allocator, &obj));
}

test "inflateHeader: a match straddling the 32-byte boundary is accepted (as git)" {
    const obj = hexBytes(
        "78012b294a4d55303436603034303033315148657836f7d1ec4d17af397b776b" ++
        "ae238fba71e8494ff044a964466a4e4ebe5e494509c33946335566ee15b757b2" ++
        "7d0f9b563f6fcee2296e5e4045e6a6a60a45a5797ac5190c377a4b39b29fbc8c" ++
        "d5bb7577e9123339bb9417c1fa260640a0505c9ac4308fab52ade3c089eb7206" ++
        "a696f7cae7e55d5ff2b20f00bd48382f"
    );
    const h = try inflateHeader(std.testing.allocator, &obj);
    try std.testing.expectEqual(@as(usize, 130), h.size);
}
