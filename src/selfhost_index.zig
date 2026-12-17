const std = @import("std");
const index = @import("pack_index.zig");
const Str = []const u8;

/// Index parsing checks strict byte order. Lowercase hex preserves that
/// order even for odd-length prefixes. The caller checks for ambiguity.
pub fn lowerBound(rows: []const index.Row, key: Str) usize {
    var lo: usize = 0;
    var hi = rows.len;
    var buf: [64]u8 = undefined;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.lessThan(u8, rows[mid].id.hex(&buf), key)) lo = mid + 1 else hi = mid;
    }
    return lo;
}
