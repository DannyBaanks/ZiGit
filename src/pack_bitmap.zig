//! Pack bitmap index v1 (BITM) reader and writer with EWAH compression.
//! Follows Documentation/technical/bitmap-format.txt (Git 2.43.0).
const std = @import("std");
const o = @import("object.zig");
const pack = @import("pack.zig");
const pi = @import("pack_index.zig");
const refs = @import("refs.zig");
const tree = @import("tree.zig");
const Repo = @import("repo.zig").Repo;
const A = std.mem.Allocator;
const Str = []const u8;

pub const magic = "BITM";
pub const opt_full_dag: u16 = 0x1;
pub const opt_hash_cache: u16 = 0x4;
pub const opt_lookup_table: u16 = 0x10;
pub const flag_reuse: u8 = 0x1;
pub const max_xor_offset: u8 = 160;

fn wordsFor(bits: usize) usize {
    return bits / 64 + @as(usize, @intFromBool(bits % 64 != 0));
}

pub const Bitset = struct {
    words: []u64,
    num_bits: usize,

    pub fn init(a: A, num_bits: usize) !Bitset {
        const nwords = wordsFor(num_bits);
        const words = try a.alloc(u64, nwords);
        @memset(words, 0);
        return .{ .words = words, .num_bits = num_bits };
    }

    pub fn clone(self: Bitset, a: A) !Bitset {
        return .{ .words = try a.dupe(u64, self.words), .num_bits = self.num_bits };
    }

    pub fn deinit(self: Bitset, a: A) void {
        a.free(self.words);
    }

    pub fn set(self: *Bitset, bit: usize) void {
        if (bit >= self.num_bits) return;
        self.words[bit >> 6] |= @as(u64, 1) << @intCast(bit & 63);
    }

    pub fn get(self: Bitset, bit: usize) bool {
        if (bit >= self.num_bits) return false;
        return (self.words[bit >> 6] & (@as(u64, 1) << @intCast(bit & 63))) != 0;
    }

    pub fn orWith(self: *Bitset, other: Bitset) void {
        const n = @min(self.words.len, other.words.len);
        for (0..n) |i| self.words[i] |= other.words[i];
    }

    pub fn xorWith(self: *Bitset, other: Bitset) void {
        const n = @min(self.words.len, other.words.len);
        for (0..n) |i| self.words[i] ^= other.words[i];
    }

    pub fn andWith(self: *Bitset, other: Bitset) void {
        const n = @min(self.words.len, other.words.len);
        for (0..n) |i| self.words[i] &= other.words[i];
        for (n..self.words.len) |i| self.words[i] = 0;
    }

    pub fn andNotWith(self: *Bitset, other: Bitset) void {
        const n = @min(self.words.len, other.words.len);
        for (0..n) |i| self.words[i] &= ~other.words[i];
    }

    pub fn popcount(self: Bitset) usize {
        var total: usize = 0;
        for (self.words) |w| total += @popCount(w);
        return total;
    }

    /// Highest set bit + 1 (0 if empty).
    pub fn effectiveBits(self: Bitset) usize {
        var i = self.words.len;
        while (i > 0) {
            i -= 1;
            if (self.words[i] != 0) {
                const high: usize = 63 - @as(usize, @clz(self.words[i]));
                return @min(self.num_bits, i * 64 + high + 1);
            }
        }
        return 0;
    }
};

/// EWAH run-length word helpers (64-bit word):
///   bit 0:      repeated bit B
///   bits 1..32: repetition count K (32 bits)
///   bits 33..63: literal word count M (31 bits)
fn rlwMake(bit: u1, run_len: u32, lit_len: u31) u64 {
    return @as(u64, bit) | (@as(u64, run_len) << 1) | (@as(u64, lit_len) << 33);
}
fn rlwBit(w: u64) u1 {
    return @truncate(w);
}
fn rlwRunLen(w: u64) u32 {
    return @truncate(w >> 1);
}
fn rlwLitLen(w: u64) u31 {
    return @truncate(w >> 33);
}

pub const Ewah = struct {
    bit_size: u32,
    words: []const u64,
    rlw_pos: u32,

    pub fn encode(a: A, words: []const u64, bit_size: usize) !Ewah {
        var out: std.ArrayList(u64) = .empty;
        errdefer out.deinit(a);
        // Trim trailing all-zero words beyond bit_size.
        var used = wordsFor(bit_size);
        if (used > words.len) used = words.len;
        while (used > 0 and words[used - 1] == 0) used -= 1;
        if (used == 0) {
            try out.append(a, 0);
            return .{ .bit_size = 0, .words = try out.toOwnedSlice(a), .rlw_pos = 0 };
        }
        var rlw_idx: usize = 0;
        try out.append(a, 0);
        var cur_bit: u1 = 0;
        var cur_run: u32 = 0;
        var cur_lit: u31 = 0;

        for (words[0..used]) |w| {
            if (w == 0 or w == std.math.maxInt(u64)) {
                const b: u1 = if (w == 0) 0 else 1;
                if (cur_lit == 0 and (cur_run == 0 or cur_bit == b) and cur_run < std.math.maxInt(u32)) {
                    cur_bit = b;
                    cur_run += 1;
                    out.items[rlw_idx] = rlwMake(cur_bit, cur_run, cur_lit);
                } else {
                    rlw_idx = out.items.len;
                    cur_bit = b;
                    cur_run = 1;
                    cur_lit = 0;
                    try out.append(a, rlwMake(cur_bit, cur_run, cur_lit));
                }
            } else {
                if (cur_lit == std.math.maxInt(u31)) {
                    rlw_idx = out.items.len;
                    cur_bit = 0;
                    cur_run = 0;
                    cur_lit = 0;
                    try out.append(a, 0);
                }
                cur_lit += 1;
                out.items[rlw_idx] = rlwMake(cur_bit, cur_run, cur_lit);
                try out.append(a, w);
            }
        }
        const effective: u32 = @intCast(@min(bit_size, used * 64));
        return .{
            .bit_size = effective,
            .words = try out.toOwnedSlice(a),
            .rlw_pos = @intCast(rlw_idx),
        };
    }

    pub fn write(self: Ewah, w: *std.Io.Writer) !void {
        try w.writeInt(u32, self.bit_size, .big);
        try w.writeInt(u32, @intCast(self.words.len), .big);
        for (self.words) |word| try w.writeInt(u64, word, .big);
        try w.writeInt(u32, self.rlw_pos, .big);
    }

    pub fn parse(a: A, data: Str, pos: *usize, num_bits: usize) !Ewah {
        if (pos.* > data.len or data.len - pos.* < 12) return error.BadBitmap;
        const rest = data[pos.*..];
        const bit_size = std.mem.readInt(u32, rest[0..4], .big);
        const word_len: usize = std.mem.readInt(u32, rest[4..8], .big);
        // Git rounds commit bitmaps up to a complete word. Never let an
        // untrusted bit_size determine the size of the decoded allocation.
        if (wordsFor(bit_size) > wordsFor(num_bits) or word_len == 0 or word_len > (rest.len - 12) / 8)
            return error.BadBitmap;
        const end = 8 + word_len * 8;
        const rlw_pos = std.mem.readInt(u32, rest[end..][0..4], .big);
        if (rlw_pos >= word_len) return error.BadBitmap;
        const words = try a.alloc(u64, word_len);
        errdefer a.free(words);
        for (words, 0..) |*slot, i| slot.* = std.mem.readInt(u64, rest[8 + i * 8 ..][0..8], .big);
        const ew: Ewah = .{ .bit_size = bit_size, .words = words, .rlw_pos = rlw_pos };
        try ew.expand(null);
        pos.* += end + 4;
        return ew;
    }

    // Validate even the type maps and entries that this query won't decode.
    fn expand(self: Ewah, output: ?[]u64) !void {
        const limit = wordsFor(self.bit_size);
        var dst: usize = 0;
        var i: usize = 0;
        var last: usize = 0;
        while (i < self.words.len) {
            last = i;
            const rlw = self.words[i];
            i += 1;
            const run: usize = rlwRunLen(rlw);
            const lit: usize = rlwLitLen(rlw);
            if (run > limit - dst or lit > limit - dst - run or lit > self.words.len - i)
                return error.BadBitmap;
            if (output) |words| {
                @memset(words[dst..][0..run], if (rlwBit(rlw) == 1) std.math.maxInt(u64) else 0);
                @memcpy(words[dst + run ..][0..lit], self.words[i..][0..lit]);
            }
            dst += run + lit;
            i += lit;
        }
        if (self.words.len == 0 or last != self.rlw_pos or dst != limit) return error.BadBitmap;
    }

    pub fn decode(self: Ewah, a: A, num_bits: usize) !Bitset {
        if (wordsFor(self.bit_size) > wordsFor(num_bits)) return error.BadBitmap;
        const bs = try Bitset.init(a, num_bits);
        errdefer bs.deinit(a);
        try self.expand(bs.words);
        // Mask trailing unused bits beyond num_bits if any.
        if (bs.words.len > 0 and (bs.num_bits & 63) != 0) {
            const mask = (@as(u64, 1) << @intCast(bs.num_bits & 63)) - 1;
            bs.words[bs.words.len - 1] &= mask;
        }
        return bs;
    }
};

pub const Entry = struct {
    commit_pos: u32, // position in .idx (lexicographic order)
    xor_offset: u8,
    flags: u8,
    ewah: Ewah,
};

pub const Bitmap = struct {
    flags: u16,
    pack_sum: o.Oid,
    num_objects: usize,
    commits: Ewah,
    trees: Ewah,
    blobs: Ewah,
    tags: Ewah,
    entries: []Entry,
    by_idx_pos: std.AutoHashMapUnmanaged(u32, usize) = .empty,

    pub fn parse(a: A, algo: o.Algo, data: Str, num_objects: usize) !Bitmap {
        var body = try pack.checked(algo, data);
        const h = algo.len();
        if (body.len < 12 + h) return error.BadBitmap;
        if (!std.mem.eql(u8, body[0..4], magic)) return error.BadBitmap;
        const version = std.mem.readInt(u16, body[4..6], .big);
        if (version != 1) return error.BadBitmap;
        const flags = std.mem.readInt(u16, body[6..8], .big);
        if ((flags & opt_full_dag) == 0) return error.BadBitmap;
        const entry_count = std.mem.readInt(u32, body[8..12], .big);
        const pack_sum = o.Oid.fromBytes(algo, body[12 .. 12 + h]);
        var pos: usize = 12 + h;

        // Optional tables follow the entries and cannot supply missing EWAH bytes.
        if (entry_count > num_objects) return error.BadBitmap;
        if (flags & opt_hash_cache != 0) {
            if (num_objects > (body.len - pos) / 4) return error.BadBitmap;
            body = body[0 .. body.len - num_objects * 4];
        }
        if (flags & opt_lookup_table != 0) {
            if (entry_count > (body.len - pos) / 16) return error.BadBitmap;
            body = body[0 .. body.len - @as(usize, entry_count) * 16];
        }
        const commits = try Ewah.parse(a, body, &pos, num_objects);
        const trees = try Ewah.parse(a, body, &pos, num_objects);
        const blobs = try Ewah.parse(a, body, &pos, num_objects);
        const tags = try Ewah.parse(a, body, &pos, num_objects);

        // Each entry needs six header bytes and at least one RLW (20 bytes).
        if (entry_count > (body.len - pos) / 26) return error.BadBitmap;
        const entries = try a.alloc(Entry, entry_count);
        var by_idx: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        for (entries, 0..) |*e, i| {
            if (body.len - pos < 6) return error.BadBitmap;
            const cpos = std.mem.readInt(u32, body[pos..][0..4], .big);
            const xor_off = body[pos + 4];
            const eflags = body[pos + 5];
            pos += 6;
            if (cpos >= num_objects or xor_off > max_xor_offset or xor_off > i) return error.BadBitmap;
            const ewah = try Ewah.parse(a, body, &pos, num_objects);
            e.* = .{ .commit_pos = cpos, .xor_offset = xor_off, .flags = eflags, .ewah = ewah };
            const slot = try by_idx.getOrPut(a, cpos);
            if (slot.found_existing) return error.BadBitmap;
            slot.value_ptr.* = i;
        }
        if (pos != body.len) return error.BadBitmap;
        return .{
            .flags = flags,
            .pack_sum = pack_sum,
            .num_objects = num_objects,
            .commits = commits,
            .trees = trees,
            .blobs = blobs,
            .tags = tags,
            .entries = entries,
            .by_idx_pos = by_idx,
        };
    }

    pub fn resolve(self: *const Bitmap, a: A, entry_idx: usize) !Bitset {
        var chain: [max_xor_offset + 1]usize = undefined;
        var depth: usize = 0;
        var cur = entry_idx;
        while (true) {
            if (cur >= self.entries.len or depth >= chain.len) return error.BadBitmap;
            chain[depth] = cur;
            depth += 1;
            const off = self.entries[cur].xor_offset;
            if (off == 0) break;
            if (off > cur) return error.BadBitmap;
            cur -= off;
        }
        var result = try self.entries[chain[depth - 1]].ewah.decode(a, self.num_objects);
        var d = depth - 1;
        while (d > 0) {
            d -= 1;
            const layer = try self.entries[chain[d]].ewah.decode(a, self.num_objects);
            defer layer.deinit(a);
            result.xorWith(layer);
        }
        return result;
    }
};

/// Build a .bitmap file for a full-closure packfile `p` with index `idx`.
/// Returns `error.IncompletePack` if any reachable edge leaves the pack.
pub fn build(a: A, r: *const Repo, p: pack.Pack, idx: pi.Index) !Str {
    const n = p.entries.len;
    var type_bits = [4]Bitset{
        try Bitset.init(a, n),
        try Bitset.init(a, n),
        try Bitset.init(a, n),
        try Bitset.init(a, n),
    };
    var commit_indices: std.ArrayList(usize) = .empty;
    for (p.entries, 0..) |e, pack_pos| {
        switch (e.kind) {
            .commit => {
                type_bits[0].set(pack_pos);
                try commit_indices.append(a, pack_pos);
            },
            .tree => type_bits[1].set(pack_pos),
            .blob => type_bits[2].set(pack_pos),
            .tag => type_bits[3].set(pack_pos),
        }
    }

    // Parse commit parents & root tree for every commit in the pack.
    const CommitMeta = struct {
        pack_pos: usize,
        idx_pos: u32,
        tree_pos: usize,
        parents: []usize,
        in_degree: usize = 0,
        children: std.ArrayList(usize) = .empty,
    };
    const nc = commit_indices.items.len;
    var pack_to_cidx: std.AutoHashMapUnmanaged(usize, usize) = .empty;
    try pack_to_cidx.ensureTotalCapacity(a, @intCast(nc));
    for (commit_indices.items, 0..) |pp, ci| pack_to_cidx.putAssumeCapacity(pp, ci);

    const metas = try a.alloc(CommitMeta, nc);
    var reader_repo = r.*;
    reader_repo.gpa = std.heap.smp_allocator;
    for (commit_indices.items, 0..) |pp, ci| {
        const e = p.entries[pp];
        const idx_pos = idx.lowerBound(e.id);
        if (idx_pos >= idx.rows.len or !idx.rows[idx_pos].id.eql(e.id)) return error.IncompletePack;
        const obj = try p.read(&reader_repo.pack_cache.bases, pp);
        defer obj.deinit(std.heap.smp_allocator);
        var lines = std.mem.splitScalar(u8, obj.data, '\n');
        const first = lines.next() orelse return error.BadCommit;
        if (!std.mem.startsWith(u8, first, "tree ")) return error.BadCommit;
        const tree_oid = try o.Oid.parseHex(r.algo, first[5..]);
        const tree_pos = p.by_id.get(tree_oid) orelse return error.IncompletePack;
        var pars: std.ArrayList(usize) = .empty;
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "parent ")) break;
            const poid = try o.Oid.parseHex(r.algo, line[7..]);
            const ppp = p.by_id.get(poid) orelse return error.IncompletePack;
            const pci = pack_to_cidx.get(ppp) orelse return error.IncompletePack;
            try pars.append(a, pci);
        }
        metas[ci] = .{
            .pack_pos = pp,
            .idx_pos = @intCast(idx_pos),
            .tree_pos = tree_pos,
            .parents = try pars.toOwnedSlice(a),
        };
    }

    // Build parent -> children edges for topological order (parents before children).
    for (metas, 0..) |*m, ci| {
        m.in_degree = m.parents.len;
        for (m.parents) |pci| {
            try metas[pci].children.append(a, ci);
        }
    }
    var topo: std.ArrayList(usize) = .empty;
    var q: std.ArrayList(usize) = .empty;
    for (metas, 0..) |m, ci| {
        if (m.in_degree == 0) try q.append(a, ci);
    }
    var qh: usize = 0;
    while (qh < q.items.len) : (qh += 1) {
        const u = q.items[qh];
        try topo.append(a, u);
        for (metas[u].children.items) |v| {
            metas[v].in_degree -= 1;
            if (metas[v].in_degree == 0) try q.append(a, v);
        }
    }
    if (topo.items.len != nc) return error.IncompletePack;

    // Decide which commits to emit bitmaps for:
    // All tips (commits with no children, plus any commit pointed to by a ref)
    // and every commit if nc <= 256, else periodic spacing to keep file compact.
    const selected = try a.alloc(bool, nc);
    @memset(selected, false);
    const step: usize = if (nc <= 256) 1 else @max(1, nc / 256);
    for (topo.items, 0..) |ci, order_i| {
        if (metas[ci].children.items.len == 0 or (order_i % step == 0)) selected[ci] = true;
    }
    // Also mark all ref tips if they are commits in this pack.
    var store: refs.Store = .{ .repo = r };
    if (store.list()) |ref_list| {
        for (ref_list) |ref| {
            const raw = ref.value.oid orelse continue;
            const cid = refs.peel(r, raw, .commit) catch continue;
            if (p.by_id.get(cid)) |pp| {
                if (pack_to_cidx.get(pp)) |ci| selected[ci] = true;
            }
        }
    } else |_| {}

    // Compute full reachability bitsets bottom-up in topological order,
    // pruning already-visited subtrees and freeing bitsets once no child needs them.
    const remaining_children = try a.alloc(usize, nc);
    for (metas, 0..) |m, ci| remaining_children[ci] = m.children.items.len;
    const bitsets = try a.alloc(?Bitset, nc);
    @memset(bitsets, null);
    defer for (bitsets) |maybe| if (maybe) |bs| bs.deinit(a);

    var selected_order: std.ArrayList(usize) = .empty;
    for (topo.items) |ci| {
        var bs = try Bitset.init(a, n);
        bs.set(metas[ci].pack_pos);
        for (metas[ci].parents) |pci| {
            bs.orWith(bitsets[pci].?);
        }
        try markTree(a, &reader_repo, p, metas[ci].tree_pos, &bs);
        bitsets[ci] = bs;
        if (selected[ci]) try selected_order.append(a, ci);
        for (metas[ci].parents) |pci| {
            remaining_children[pci] -= 1;
            if (remaining_children[pci] == 0 and !selected[pci]) {
                bitsets[pci].?.deinit(a);
                bitsets[pci] = null;
            }
        }
    }

    // Emit header + 4 type EWAHs + selected commit entries (newest first, with bounded XOR).
    var out = std.Io.Writer.Allocating.init(a);
    const w = &out.writer;
    try w.writeAll(magic);
    try w.writeInt(u16, 1, .big);
    try w.writeInt(u16, opt_full_dag, .big);
    try w.writeInt(u32, @intCast(selected_order.items.len), .big);
    try w.writeAll(p.sum.bytes());

    for (type_bits) |tb| {
        const ew = try Ewah.encode(a, tb.words, tb.effectiveBits());
        try ew.write(w);
    }

    // Keep a small sliding window of recent emitted bitsets for XOR compression.
    const xor_window: usize = 10;
    const max_xor_chain: u8 = 10;
    var emitted_ci: std.ArrayList(usize) = .empty;
    var emitted_depth: std.ArrayList(u8) = .empty;

    var rev_i = selected_order.items.len;
    while (rev_i > 0) {
        rev_i -= 1;
        const ci = selected_order.items[rev_i];
        const bs = bitsets[ci].?;
        var best_ew = try Ewah.encode(a, bs.words, n);
        var best_xor: u8 = 0;
        var best_depth: u8 = 0;

        const emitted_len = emitted_ci.items.len;
        const lookback = @min(emitted_len, xor_window);
        var tmp_bs = try Bitset.init(a, n);
        defer tmp_bs.deinit(a);
        for (1..lookback + 1) |dist| {
            const prev_idx = emitted_len - dist;
            if (emitted_depth.items[prev_idx] >= max_xor_chain) continue;
            const prev_bs = bitsets[emitted_ci.items[prev_idx]].?;
            @memcpy(tmp_bs.words, bs.words);
            tmp_bs.xorWith(prev_bs);
            const cand = try Ewah.encode(a, tmp_bs.words, n);
            if (cand.words.len < best_ew.words.len) {
                best_ew = cand;
                best_xor = @intCast(dist);
                best_depth = emitted_depth.items[prev_idx] + 1;
            }
        }
        try w.writeInt(u32, metas[ci].idx_pos, .big);
        try w.writeByte(best_xor);
        try w.writeByte(flag_reuse);
        try best_ew.write(w);
        try emitted_ci.append(a, ci);
        try emitted_depth.append(a, best_depth);
    }

    const sum = pack.checksum(p.sum.algo, w.buffered());
    try w.writeAll(sum.bytes());
    return w.buffered();
}

fn markTree(a: A, r: *Repo, p: pack.Pack, tree_pos: usize, bs: *Bitset) !void {
    if (bs.get(tree_pos)) return;
    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(a);
    bs.set(tree_pos);
    try stack.append(a, tree_pos);
    while (stack.pop()) |pos| {
        const obj = try p.read(&r.pack_cache.bases, pos);
        defer obj.deinit(std.heap.smp_allocator);
        if (obj.kind != .tree) return error.IncompletePack;
        var it = tree.iterate(r.algo, obj.data);
        while (try it.next()) |entry| {
            if (entry.mode == 0o160000) continue; // gitlink
            const child_pos = p.by_id.get(entry.oid) orelse return error.IncompletePack;
            if (bs.get(child_pos)) continue;
            bs.set(child_pos);
            if (entry.isTree()) try stack.append(a, child_pos);
        }
    }
}

/// Loaded pack + idx + rev + bitmap for fast rev-list queries.
pub const Loaded = struct {
    bm: Bitmap,
    idx: pi.Index,
    pack_to_idx: []u32, // pack_pos -> idx_pos
    idx_to_pack: []u32, // idx_pos -> pack_pos
    pack_path: Str,

    pub fn open(a: A, r: *const Repo) !?Loaded {
        var dir = r.commonDir().openDir(r.io, "objects/pack", .{ .iterate = true }) catch return null;
        defer dir.close(r.io);
        var it = dir.iterate();
        while (try it.next(r.io)) |file| {
            if (!std.mem.endsWith(u8, file.name, ".bitmap")) continue;
            const stem = file.name[0 .. file.name.len - 7];
            const idx_name = try std.fmt.allocPrint(a, "{s}.idx", .{stem});
            const idx_bytes = dir.readFileAlloc(r.io, idx_name, a, .unlimited) catch continue;
            const idx = pi.parse(a, r.algo, idx_bytes) catch continue;
            const bm_bytes = dir.readFileAlloc(r.io, file.name, a, .unlimited) catch continue;
            const bm = Bitmap.parse(a, r.algo, bm_bytes, idx.rows.len) catch |err| {
                if (err == error.OutOfMemory) return err;
                try std.Io.File.stderr().writeStreamingAll(r.io, "error: corrupted bitmap index\n");
                continue;
            };
            if (!bm.pack_sum.eql(idx.sum)) continue;

            // Build pack_pos <-> idx_pos mapping by sorting rows by pack offset.
            const n = idx.rows.len;
            const Pair = struct { off: u64, idx_pos: u32 };
            const pairs = try a.alloc(Pair, n);
            for (idx.rows, 0..) |row, i| pairs[i] = .{ .off = row.offset, .idx_pos = @intCast(i) };
            std.mem.sort(Pair, pairs, {}, struct {
                fn less(_: void, x: Pair, y: Pair) bool {
                    return x.off < y.off;
                }
            }.less);
            const pack_to_idx = try a.alloc(u32, n);
            const idx_to_pack = try a.alloc(u32, n);
            for (pairs, 0..) |pair, pp| {
                pack_to_idx[pp] = pair.idx_pos;
                idx_to_pack[pair.idx_pos] = @intCast(pp);
            }
            return .{
                .bm = bm,
                .idx = idx,
                .pack_to_idx = pack_to_idx,
                .idx_to_pack = idx_to_pack,
                .pack_path = try std.fmt.allocPrint(a, "objects/pack/{s}.pack", .{stem}),
            };
        }
        return null;
    }

    pub fn packPosOf(self: *const Loaded, id: o.Oid) ?usize {
        const ip = self.idx.lowerBound(id);
        if (ip >= self.idx.rows.len or !self.idx.rows[ip].id.eql(id)) return null;
        return self.idx_to_pack[ip];
    }

    /// Accumulate all objects reachable from `root` into `dest`.
    /// Returns false if `root` or any unbitmapped ancestor is outside the bitmapped pack.
    fn accumulate(self: *const Loaded, a: A, r: *const Repo, root: o.Oid, dest: *Bitset, include_objects: bool) !bool {
        var pending: std.ArrayList(o.Oid) = .empty;
        defer pending.deinit(a);
        try pending.append(a, root);
        var seen: std.AutoHashMapUnmanaged(o.Oid, void) = .empty;
        defer seen.deinit(a);
        while (pending.pop()) |cid| {
            if ((try seen.getOrPut(a, cid)).found_existing) continue;
            const ip = self.idx.lowerBound(cid);
            if (ip >= self.idx.rows.len or !self.idx.rows[ip].id.eql(cid)) return false;
            const pp = self.idx_to_pack[ip];
            if (dest.get(pp)) continue;
            if (self.bm.by_idx_pos.get(@intCast(ip))) |entry_idx| {
                const resolved = try self.bm.resolve(a, entry_idx);
                defer resolved.deinit(a);
                dest.orWith(resolved);
                continue;
            }
            // Commit not directly bitmapped: walk parents until hitting bitmapped commits.
            dest.set(pp);
            var rr = r.*;
            rr.gpa = std.heap.smp_allocator;
            const obj = rr.readObject(&cid) catch return false;
            defer obj.deinit(std.heap.smp_allocator);
            if (obj.kind != .commit) return false;
            var lines = std.mem.splitScalar(u8, obj.data, '\n');
            const first = lines.next() orelse return false;
            if (include_objects and std.mem.startsWith(u8, first, "tree ")) {
                const tid = o.Oid.parseHex(r.algo, first[5..]) catch return false;
                if (!try self.markTreeFromRepo(a, &rr, tid, dest)) return false;
            }
            while (lines.next()) |line| {
                if (!std.mem.startsWith(u8, line, "parent ")) break;
                const poid = o.Oid.parseHex(r.algo, line[7..]) catch return false;
                try pending.append(a, poid);
            }
        }
        return true;
    }

    fn markTreeFromRepo(self: *const Loaded, a: A, r: *Repo, tid: o.Oid, dest: *Bitset) !bool {
        const root_pp = self.packPosOf(tid) orelse return false;
        if (dest.get(root_pp)) return true;
        var stack: std.ArrayList(o.Oid) = .empty;
        defer stack.deinit(a);
        dest.set(root_pp);
        try stack.append(a, tid);
        while (stack.pop()) |cur| {
            const obj = r.readObject(&cur) catch return false;
            defer obj.deinit(std.heap.smp_allocator);
            if (obj.kind != .tree) return false;
            var it = tree.iterate(r.algo, obj.data);
            while (try it.next()) |entry| {
                if (entry.mode == 0o160000) continue;
                const cpp = self.packPosOf(entry.oid) orelse return false;
                if (dest.get(cpp)) continue;
                dest.set(cpp);
                if (entry.isTree()) try stack.append(a, entry.oid);
            }
        }
        return true;
    }

    /// Compute reachability bitset for includes minus excludes.
    /// Returns null if bitmap index cannot satisfy the query (caller falls back).
    pub fn reachability(
        self: *const Loaded,
        a: A,
        r: *const Repo,
        includes: []const o.Oid,
        excludes: []const o.Oid,
        extra_tags: []const o.Oid,
        objects: bool,
    ) !?Bitset {
        var want = try Bitset.init(a, self.bm.num_objects);
        errdefer want.deinit(a);
        for (includes) |id| {
            if (!try self.accumulate(a, r, id, &want, objects)) {
                want.deinit(a);
                return null;
            }
        }
        if (objects) {
            for (extra_tags) |tid| {
                const pp = self.packPosOf(tid) orelse {
                    want.deinit(a);
                    return null;
                };
                want.set(pp);
            }
        }
        if (excludes.len > 0) {
            var have = try Bitset.init(a, self.bm.num_objects);
            defer have.deinit(a);
            for (excludes) |id| {
                if (!try self.accumulate(a, r, id, &have, objects)) {
                    want.deinit(a);
                    return null;
                }
            }
            want.andNotWith(have);
        }
        if (!objects) {
            const commits = try self.bm.commits.decode(a, self.bm.num_objects);
            defer commits.deinit(a);
            want.andWith(commits);
        }
        return want;
    }
};

/// Fast path for `rev-list --use-bitmap-index --count [--objects]`.
/// Returns null if no bitmap applies so caller falls back to normal walk.
pub fn countQuery(
    a: A,
    r: *const Repo,
    includes: []const o.Oid,
    excludes: []const o.Oid,
    extra_tags: []const o.Oid,
    objects: bool,
) !?usize {
    const loaded = (try Loaded.open(a, r)) orelse return null;
    const bits = (try loaded.reachability(a, r, includes, excludes, extra_tags, objects)) orelse return null;
    defer bits.deinit(a);
    return bits.popcount();
}

/// Fast path for `rev-list --use-bitmap-index --objects` (lists OIDs).
/// Returns false if no bitmap applies.
pub fn listObjects(
    a: A,
    r: *const Repo,
    includes: []const o.Oid,
    excludes: []const o.Oid,
    extra_tags: []const o.Oid,
    out: *std.Io.Writer,
) !bool {
    const loaded = (try Loaded.open(a, r)) orelse return false;
    const bits = (try loaded.reachability(a, r, includes, excludes, extra_tags, true)) orelse return false;
    defer bits.deinit(a);
    for (0..loaded.bm.num_objects) |pp| {
        if (!bits.get(pp)) continue;
        const id = loaded.idx.rows[loaded.pack_to_idx[pp]].id;
        try out.print("{x}\n", .{id.bytes()});
    }
    return true;
}

/// Fallback for `rev-list --objects` when no bitmap index is available or usable.
pub fn fallbackObjects(
    a: A,
    r: *const Repo,
    includes: []const o.Oid,
    excludes: []const o.Oid,
    extra_tags: []const o.Oid,
    count_only: bool,
    out: *std.Io.Writer,
) !void {
    const t = @import("transport.zig");
    var local = r.*;
    local.gpa = std.heap.smp_allocator;
    var g: t.Graph = .{ .repo = &local };
    defer g.seen.deinit(local.gpa);
    try g.walk(excludes, false, null);
    var ids: std.ArrayList(o.Oid) = .empty;
    defer ids.deinit(local.gpa);
    try g.walk(includes, false, &ids);
    for (extra_tags) |tid| {
        const gop = try g.seen.getOrPut(local.gpa, tid);
        if (!gop.found_existing) {
            gop.value_ptr.* = .tag;
            try ids.append(local.gpa, tid);
        }
    }
    if (count_only) {
        try out.print("{d}\n", .{ids.items.len});
        return;
    }
    for (ids.items) |id| {
        try out.print("{x}\n", .{id.bytes()});
    }
    _ = a;
}

test "ewah encode and decode roundtrip with runs and literals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var bs = try Bitset.init(a, 500);
    // Zero run, literal, ones run, literal, trailing zeros
    bs.set(130);
    bs.set(131);
    for (192..320) |bit| bs.set(bit); // 2 full words of 1s
    bs.set(350);

    const ew = try Ewah.encode(a, bs.words, bs.num_bits);
    var buf = std.Io.Writer.Allocating.init(a);
    try ew.write(&buf.writer);
    var pos: usize = 0;
    const parsed = try Ewah.parse(a, buf.written(), &pos, bs.num_bits);
    try std.testing.expectEqual(buf.written().len, pos);

    const decoded = try parsed.decode(a, bs.num_bits);
    try std.testing.expectEqual(bs.popcount(), decoded.popcount());
    for (0..bs.num_bits) |bit| {
        try std.testing.expectEqual(bs.get(bit), decoded.get(bit));
    }
}

test "ewah empty bitset roundtrip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bs = try Bitset.init(a, 128);
    const ew = try Ewah.encode(a, bs.words, bs.num_bits);
    try std.testing.expectEqual(@as(u32, 0), ew.bit_size);
    try std.testing.expectEqual(@as(usize, 1), ew.words.len);

    const decoded = try ew.decode(a, 128);
    try std.testing.expectEqual(@as(usize, 0), decoded.popcount());
}

test "reject truncated EWAH, invalid RLWs and expansion beyond the pack" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: std.Io.Writer.Allocating = .init(a);
    const ew: Ewah = .{ .bit_size = 64, .words = &.{ rlwMake(0, 0, 1), 1 }, .rlw_pos = 0 };
    try ew.write(&buf.writer);
    for (0..buf.written().len) |end| {
        var pos: usize = 0;
        try std.testing.expectError(error.BadBitmap, Ewah.parse(a, buf.written()[0..end], &pos, 1));
    }
    var pos: usize = std.math.maxInt(usize);
    try std.testing.expectError(error.BadBitmap, Ewah.parse(a, buf.written(), &pos, 1));
    for ([_]Ewah{
        .{ .bit_size = 64, .words = &.{rlwMake(1, std.math.maxInt(u32), 0)}, .rlw_pos = 0 },
        .{ .bit_size = 64, .words = &.{rlwMake(0, 0, 1)}, .rlw_pos = 0 },
        .{ .bit_size = 64, .words = ew.words, .rlw_pos = 1 },
        .{ .bit_size = std.math.maxInt(u32), .words = ew.words, .rlw_pos = 0 },
    }) |invalid| {
        try std.testing.expectError(error.BadBitmap, invalid.decode(a, 1));
    }
}

test "bitmap truncation with recomputed checksum cannot consume extension tables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: std.Io.Writer.Allocating = .init(a);
    const w = &buf.writer;
    try w.writeAll(magic);
    try w.writeInt(u16, 1, .big);
    try w.writeInt(u16, opt_full_dag | opt_hash_cache | opt_lookup_table, .big);
    try w.writeInt(u32, 1, .big);
    try w.writeAll(&(@as([20]u8, @splat(0))));
    const one: Ewah = .{ .bit_size = 1, .words = &.{ rlwMake(0, 0, 1), 1 }, .rlw_pos = 0 };
    try one.write(w);
    const empty: Ewah = .{ .bit_size = 0, .words = &.{0}, .rlw_pos = 0 };
    for (0..3) |_| try empty.write(w);
    const entry_offset = buf.written().len;
    try w.writeAll(&(@as([6]u8, @splat(0))));
    try one.write(w);
    try w.writeInt(u32, 0, .big);
    try w.writeInt(u64, entry_offset, .big);
    try w.writeInt(u32, std.math.maxInt(u32), .big);
    try w.writeInt(u32, 0, .big);
    for (0..buf.written().len + 1) |end| {
        const body = buf.written()[0..end];
        const data = try std.mem.concat(a, u8, &.{ body, pack.checksum(.sha1, body).bytes() });
        if (end < buf.written().len) {
            try std.testing.expectError(error.BadBitmap, Bitmap.parse(a, .sha1, data, 1));
        } else {
            const bm = try Bitmap.parse(a, .sha1, data, 1);
            try std.testing.expectError(error.BadBitmap, bm.resolve(a, bm.entries.len));
        }
    }
}
