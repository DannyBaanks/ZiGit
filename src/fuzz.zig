//! Deterministic mutation fuzzer for the object reader (inflate + header) and the
//! payload parsers that `cat-file -p` runs on untrusted bytes (tree, commit, tag).
//!
//! Seeded PRNG, no coverage feedback: every failure is reproducible from (seed, iteration).
//! `zig build test` runs a short pass; `zig build fuzz -Dfuzz-iters=N -Dfuzz-seed=S` runs longer.
//!
//! Properties checked on every input:
//!   - no panic, no leak (testing.allocator), no allocation larger than the input can justify
//!   - inflate either errors or returns an object whose length equals its declared size
//!   - a decoded object re-encodes to bytes that decode to the same object
//!   - tree/commit/tag validators and the tree printer never crash on arbitrary payloads
//!   - every OOM point in inflate unwinds without leaking (FailingAllocator)
const std = @import("std");
const object = @import("object.zig");
const tree = @import("tree.zig");
const commit = @import("commit.zig");
const Allocator = std.mem.Allocator;

pub const Stats = struct {
    iterations: u64 = 0,
    decoded: u64 = 0,
    corrupt_zlib: u64 = 0,
    bad_header: u64 = 0,
    size_mismatch: u64 = 0,
    trailing_garbage: u64 = 0,
};

/// Largest allocation inflate may make for an input of `in_len` bytes. zlib cannot expand
/// more than ~1032:1, plus the 64 KiB window and growth slack.
fn allocBudget(in_len: usize) usize {
    return in_len * 1100 + flate_window + 4096;
}
const flate_window = std.compress.flate.max_window_len;

/// Allocator that fails the test if one allocation exceeds `max`.
const CappedAllocator = struct {
    child: Allocator,
    max: usize,
    biggest: usize = 0,

    fn allocator(self: *CappedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn check(self: *CappedAllocator, len: usize) void {
        self.biggest = @max(self.biggest, len);
        if (len > self.max) std.debug.panic("allocation of {d} bytes exceeds budget {d}", .{ len, self.max });
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *CappedAllocator = @ptrCast(@alignCast(ctx));
        self.check(len);
        return self.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *CappedAllocator = @ptrCast(@alignCast(ctx));
        self.check(len);
        return self.child.rawResize(m, a, len, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *CappedAllocator = @ptrCast(@alignCast(ctx));
        self.check(len);
        return self.child.rawRemap(m, a, len, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *CappedAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, a, ra);
    }
};

/// Checks one compressed input against every property above.
pub fn checkOne(gpa: Allocator, algo: object.Algo, input: []const u8, stats: *Stats) !void {
    stats.iterations += 1;
    // Header-only decoding must never crash, and must agree with a full decode that succeeds.
    const hdr: ?object.Header = blk: {
        var hc: CappedAllocator = .{ .child = gpa, .max = allocBudget(input.len) };
        break :blk object.inflateHeader(hc.allocator(), input) catch null;
    };
    var capped: CappedAllocator = .{ .child = gpa, .max = allocBudget(input.len) };
    const cgpa = capped.allocator();

    const obj = object.inflate(cgpa, input) catch |err| {
        switch (err) {
            error.CorruptZlib => stats.corrupt_zlib += 1,
            error.BadHeader, error.UnknownType, error.HeaderTooLong => stats.bad_header += 1,
            error.SizeMismatch => stats.size_mismatch += 1,
            error.TrailingGarbage => stats.trailing_garbage += 1,
            error.OutOfMemory => return err,
        }
        return;
    };
    defer obj.deinit(cgpa);
    stats.decoded += 1;
    try std.testing.expectEqual(object.Header{ .kind = obj.kind, .size = obj.data.len }, hdr.?);

    const z = try object.deflate(gpa, obj.kind, obj.data);
    defer gpa.free(z);
    const again = try object.inflate(gpa, z);
    defer again.deinit(gpa);
    try std.testing.expectEqual(obj.kind, again.kind);
    try std.testing.expectEqualSlices(u8, obj.data, again.data);

    checkPayload(algo, obj.kind, obj.data);
}

/// Parsers must accept or reject, never crash.
pub fn checkPayload(algo: object.Algo, kind: object.Kind, data: []const u8) void {
    switch (kind) {
        .blob => {},
        .tree => {
            tree.validate(algo, data) catch {};
            var it = tree.iterate(algo, data);
            while (it.next() catch null) |_| {}
            var sink_buf: [256]u8 = undefined;
            var sink: std.Io.Writer.Discarding = .init(&sink_buf);
            tree.print(&sink.writer, algo, data) catch {};
        },
        .commit => commit.validateCommit(algo, data) catch {},
        .tag => commit.validateTag(algo, data) catch {},
    }
}

/// Seed inputs: one valid object of each kind, plus edge sizes.
pub fn seedPayloads(algo: object.Algo) [8]struct { object.Kind, []const u8 } {
    _ = algo; // both algorithms get both sets: a mismatched oid length is a useful input too
    return .{
        .{ .blob, "" },
        .{ .blob, "hello\n" },
        .{ .blob, "\x00\x01\x02\xff" ** 64 },
        .{ .tree, "" },
        .{ .tree, "100644 a\x00" ++ "\x11" ** 32 ++ "40000 d\x00" ++ "\x22" ** 32 },
        .{ .commit, "tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904\nauthor A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nm\n" },
        .{ .tag, "object 4b825dc642cb6eb9a060e54bf8d69288fbee4904\ntype tree\ntag v\ntagger T <t@e> 1 +0000\n\nr\n" },
        .{ .commit, "tree 6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321\nauthor A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nm\n" },
    };
}

const Mutation = enum { flip, set, truncate, insert, delete, dup, splice_header, raw_header };

/// Produces one mutated compressed input from a random seed. Caller owns the result.
fn mutate(gpa: Allocator, rand: std.Random, algo: object.Algo) ![]u8 {
    const seeds = seedPayloads(algo);
    const seed = seeds[rand.uintLessThan(usize, seeds.len)];
    const m = rand.enumValue(Mutation);
    switch (m) {
        // Rewrite the inflated bytes (header included) and recompress: reaches the header
        // parser and the size check, which byte flips in a zlib stream rarely do.
        .splice_header, .raw_header => {
            var hdr_buf: [object.max_header_len]u8 = undefined;
            const real = object.header(&hdr_buf, seed[0], seed[1].len);
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(gpa);
            if (m == .splice_header) {
                const kinds = [_][]const u8{ "blob", "tree", "commit", "tag", "blub", "", "BLOB", "blob\x00", "tag " };
                const sizes = [_][]const u8{ "0", "00", "-1", "+3", " 3", "3 ", "18446744073709551615", "18446744073709551616", "99999999999999999999999", "4294967296", "1e3", "" };
                try buf.appendSlice(gpa, kinds[rand.uintLessThan(usize, kinds.len)]);
                if (rand.boolean()) try buf.append(gpa, ' ');
                if (rand.boolean()) {
                    try buf.print(gpa, "{d}", .{seed[1].len + rand.intRangeAtMost(usize, 0, 4) -% 2});
                } else {
                    try buf.appendSlice(gpa, sizes[rand.uintLessThan(usize, sizes.len)]);
                }
                if (rand.uintLessThan(u8, 8) != 0) try buf.append(gpa, 0);
            } else {
                try buf.appendSlice(gpa, real);
                const at = rand.uintLessThan(usize, real.len);
                buf.items[at] = rand.int(u8);
            }
            try buf.appendSlice(gpa, seed[1]);
            return deflateBytes(gpa, buf.items);
        },
        else => {},
    }

    const z = try object.deflate(gpa, seed[0], seed[1]);
    var list: std.ArrayList(u8) = .fromOwnedSlice(z);
    errdefer list.deinit(gpa);
    const rounds = 1 + rand.uintLessThan(usize, 4);
    for (0..rounds) |_| {
        if (list.items.len == 0) break;
        const at = rand.uintLessThan(usize, list.items.len);
        switch (m) {
            .flip => list.items[at] ^= @as(u8, 1) << rand.int(u3),
            .set => list.items[at] = rand.int(u8),
            .truncate => list.shrinkRetainingCapacity(at),
            .insert => try list.insert(gpa, at, rand.int(u8)),
            .delete => _ = list.orderedRemove(at),
            .dup => try list.appendSlice(gpa, try gpa.dupe(u8, list.items[at..])),
            .splice_header, .raw_header => unreachable,
        }
    }
    return list.toOwnedSlice(gpa);
}

fn deflateBytes(gpa: Allocator, bytes: []const u8) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(gpa, 64);
    errdefer out.deinit();
    const window = try gpa.alloc(u8, flate_window);
    defer gpa.free(window);
    var c = try std.compress.flate.Compress.init(&out.writer, window, .zlib, .default);
    try c.writer.writeAll(bytes);
    try c.finish();
    return out.toOwnedSlice();
}

/// Called with each compressed input before it is decoded (to capture a crashing input).
pub var trace: ?*const fn (input: []const u8) void = null;

/// Runs `iterations` mutated inputs per hash algorithm from `seed`.
pub fn run(gpa: Allocator, seed: u64, iterations: u64) !Stats {
    var stats: Stats = .{};
    var prng: std.Random.DefaultPrng = .init(seed);
    const rand = prng.random();
    for ([_]object.Algo{ .sha1, .sha256 }) |algo| {
        for (0..iterations) |_| {
            // Arena per input: the mutator's scratch (e.g. `dup`) is freed in one go,
            // while checkOne itself runs on the leak-checking allocator.
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const input = try mutate(arena.allocator(), rand, algo);
            if (trace) |f| f(input);
            try checkOne(gpa, algo, input, &stats);
            // Raw payload fuzz: arbitrary bytes straight into the parsers.
            const raw = try arena.allocator().alloc(u8, rand.uintLessThan(usize, 200));
            rand.bytes(raw);
            if (raw.len > 0 and rand.boolean()) {
                // keep it mostly ASCII-structured so line-based parsers get past the first check
                for (raw) |*b| b.* = "tree parent author committer object type tag tagger <>@ +-0123456789abcdef\n\x00 "[b.* % 74];
            }
            @import("pktline.zig").fuzz(raw);
            @import("pktline.zig").fuzz(input);
            checkPayload(algo, rand.enumValue(object.Kind), raw);
            const a = arena.allocator();
            const delta = @import("delta.zig");
            const pack = @import("pack.zig");
            _ = delta.apply(a, input, raw, 65536) catch {};
            // Preserve the pack trailer so mutations reach the entry and zlib parsers.
            const body = try std.mem.concat(a, u8, &.{ "PACK\x00\x00\x00\x02\x00\x00\x00\x01", if (raw.len > 0) raw[0..1] else "0", input });
            const bytes = try std.mem.concat(a, u8, &.{ body, pack.checksum(algo, body).bytes() });
            _ = pack.decode(a, algo, bytes) catch {};
        }
    }
    return stats;
}

const testing = std.testing;

test "fuzz object reader (short deterministic pass)" {
    const stats = try run(testing.allocator, 0x5eed_2a17, 3000);
    // The mutator must reach every outcome, or it is not exercising the reader.
    try testing.expect(stats.decoded > 0);
    try testing.expect(stats.corrupt_zlib > 0);
    try testing.expect(stats.bad_header > 0);
    try testing.expect(stats.size_mismatch > 0);
    try testing.expect(stats.trailing_garbage > 0);
}

test "a tiny object declaring a huge size does not allocate it" {
    for ([_][]const u8{ "blob 18446744073709551615\x00abc", "blob 4294967296\x00", "tree 999999999999\x00x" }) |raw| {
        const z = try deflateBytes(testing.allocator, raw);
        defer testing.allocator.free(z);
        var stats: Stats = .{};
        try checkOne(testing.allocator, .sha1, z, &stats);
        try testing.expectEqual(@as(u64, 1), stats.size_mismatch + stats.bad_header);
    }
}

test "inflate unwinds cleanly at every allocation failure" {
    const z = try object.deflate(testing.allocator, .blob, "x" ** 5000);
    defer testing.allocator.free(z);
    try testing.checkAllAllocationFailures(testing.allocator, inflateAndFree, .{z});
}

fn inflateAndFree(gpa: Allocator, z: []const u8) !void {
    const obj = try object.inflate(gpa, z);
    obj.deinit(gpa);
}

test "regression: truncated stream that crashed std's inflater (Zig 0.16 tossBitsShort)" {
    const input = @embedFile("fuzz_corpus/flate-toss-past-end.zlib");
    var stats: Stats = .{};
    try checkOne(testing.allocator, .sha1, input, &stats);
    try testing.expectEqual(@as(u64, 1), stats.corrupt_zlib + stats.bad_header);
}
