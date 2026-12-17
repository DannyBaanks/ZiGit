//! `zig build fuzz`: long deterministic pass of src/fuzz.zig (ReleaseSafe, leak-checked).
const std = @import("std");
const fuzz = @import("fuzz.zig");
const options = @import("fuzz_options");

pub fn main(init: std.process.Init) !void {
    var debug_alloc: std.heap.DebugAllocator(.{}) = .init;
    defer if (debug_alloc.deinit() == .leak) @panic("leak");
    const stats = try fuzz.run(debug_alloc.allocator(), options.seed, options.iters);
    var buf: [512]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(init.io, &buf);
    try w.interface.print("fuzz seed=0x{x} inputs={d} decoded={d} corrupt_zlib={d} bad_header={d} size_mismatch={d} trailing_garbage={d}\n", .{
        options.seed, stats.iterations, stats.decoded, stats.corrupt_zlib, stats.bad_header, stats.size_mismatch, stats.trailing_garbage,
    });
    try w.interface.flush();
}
