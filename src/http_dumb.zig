//! Dumb HTTP protocol support: info/refs + HEAD discovery, loose objects,
//! objects/info/packs (.idx + .pack), alternates, and pack synthesis.
const std = @import("std");
const Ctx = @import("main.zig").Ctx;
const Repo = @import("repo.zig").Repo;
const o = @import("object.zig");
const tree = @import("tree.zig");
const commit = @import("commit.zig");
const pack = @import("pack.zig");
const pack_index = @import("pack_index.zig");
const pack_cache = @import("pack_cache.zig");
const delta = @import("delta.zig");
const pkt = @import("pktline.zig");
const refs = @import("refs.zig");
const t = @import("transport.zig");
const http_client = @import("http_client.zig");
const Oid = o.Oid;
const Str = []const u8;
const eq = t.eq;
const starts = t.starts;
const fmt = t.fmt;
const hex = t.hex;

pub const DumbRef = struct {
    name: Str,
    id: Oid,
    peeled: ?Oid = null,
};

pub const Discovery = struct {
    algo: o.Algo = .sha1,
    head_target: ?Str = null,
    head_id: ?Oid = null,
    refs: std.ArrayList(DumbRef) = .empty,
};

/// Parse dumb HTTP `info/refs` body and fetch `HEAD` to synthesize a protocol v0 advertisement.
pub fn discover(c: *Ctx, client: *http_client.HttpClient, base: Str, info_refs_body: Str) !Discovery {
    const a = c.gpa;
    var disc: Discovery = .{};
    var detected_algo: ?o.Algo = null;

    var lines = std.mem.splitScalar(u8, info_refs_body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.BadAdvertisement;
        const oid_hex = line[0..tab];
        const name = line[tab + 1 ..];
        const algo: o.Algo = if (oid_hex.len == 64) .sha256 else if (oid_hex.len == 40) .sha1 else return error.BadAdvertisement;
        if (detected_algo) |prev| {
            if (prev != algo) return error.BadAdvertisement;
        } else {
            detected_algo = algo;
            disc.algo = algo;
        }
        const id = try Oid.parseHex(algo, oid_hex);
        if (std.mem.endsWith(u8, name, "^{}")) {
            if (disc.refs.items.len > 0 and eq(disc.refs.getLast().name, name[0 .. name.len - 3])) {
                disc.refs.items[disc.refs.items.len - 1].peeled = id;
            }
        } else if (starts(name, "refs/") and refs.valid(name, false, false)) {
            try disc.refs.append(a, .{ .name = try a.dupe(u8, name), .id = id });
        }
    }

    // Fetch /HEAD to discover default branch symref or detached HEAD.
    const head_res = client.send("GET", fmt(c, "{s}/HEAD", .{base}), null, &.{}, null, true) catch null;
    if (head_res) |res| {
        if (res.status == 200) {
            const body = std.mem.trim(u8, res.body, " \t\r\n");
            if (starts(body, "ref:")) {
                const target = std.mem.trim(u8, body[4..], " \t");
                if (refs.valid(target, false, false)) {
                    disc.head_target = try a.dupe(u8, target);
                    for (disc.refs.items) |r| {
                        if (eq(r.name, target)) {
                            disc.head_id = r.id;
                            break;
                        }
                    }
                }
            } else if (body.len == 40 or body.len == 64) {
                const algo: o.Algo = if (body.len == 64) .sha256 else .sha1;
                if (detected_algo == null) disc.algo = algo;
                disc.head_id = Oid.parseHex(disc.algo, body) catch null;
            }
        }
    }
    return disc;
}

/// Write a protocol v0 pkt-line advertisement from dumb HTTP discovery results.
pub fn writeAdvertisement(c: *Ctx, disc: *const Discovery, w: *std.Io.Writer) !void {
    const sym = if (disc.head_target) |target| fmt(c, " symref=HEAD:{s}", .{target}) else "";
    const caps = fmt(c, "\x00side-band-64k ofs-delta no-progress{s} object-format={s}", .{ sym, @tagName(disc.algo) });
    var first = true;
    if (disc.head_id) |hid| {
        try pkt.write(w, fmt(c, "{s} HEAD{s}\n", .{ hex(c, hid), caps }));
        first = false;
    }
    for (disc.refs.items) |r| {
        try pkt.write(w, fmt(c, "{s} {s}{s}\n", .{ hex(c, r.id), r.name, if (first) caps else "" }));
        first = false;
        if (r.peeled) |peeled| {
            try pkt.write(w, fmt(c, "{s} {s}^{{}}\n", .{ hex(c, peeled), r.name }));
        }
    }
    if (first) {
        const zero: Oid = .{ .algo = disc.algo };
        try pkt.write(w, fmt(c, "{s} capabilities^{{}}{s}\n", .{ hex(c, zero), caps }));
    }
    try pkt.control(w, .flush);
}

const RemotePack = struct {
    objects_url: Str,
    name: Str, // e.g. "pack-<hex>" without .pack/.idx
    idx_loaded: bool = false,
    idx: ?pack_index.Index = null,
    pack_loaded: bool = false,
};

pub const Fetcher = struct {
    c: *Ctx,
    client: *http_client.HttpClient,
    base: Str,
    algo: o.Algo,
    local_repo: ?*const Repo = null,
    objects_urls: std.ArrayList(Str) = .empty,
    packs_loaded: bool = false,
    remote_packs: std.ArrayList(RemotePack) = .empty,
    objects: std.AutoHashMapUnmanaged(Oid, o.Object) = .empty,
    order: std.ArrayList(Oid) = .empty,
    visited: std.AutoHashMapUnmanaged(Oid, void) = .empty,
    verbose: bool = false,

    pub fn init(c: *Ctx, client: *http_client.HttpClient, base: Str, algo: o.Algo, local_repo: ?*const Repo) !Fetcher {
        var self: Fetcher = .{
            .c = c,
            .client = client,
            .base = std.mem.trimEnd(u8, base, "/"),
            .algo = algo,
            .local_repo = local_repo,
        };
        try self.objects_urls.append(c.gpa, fmt(c, "{s}/objects", .{self.base}));
        return self;
    }

    fn loadPacksAndAlternates(self: *Fetcher) !void {
        if (self.packs_loaded) return;
        self.packs_loaded = true;
        const c = self.c;
        const a = c.gpa;

        var idx: usize = 0;
        while (idx < self.objects_urls.items.len) : (idx += 1) {
            const obj_base = self.objects_urls.items[idx];
            // Load objects/info/packs
            if (self.client.send("GET", fmt(c, "{s}/info/packs", .{obj_base}), null, &.{}, null, true)) |res| {
                if (res.status == 200) {
                    var lines = std.mem.splitScalar(u8, res.body, '\n');
                    while (lines.next()) |raw_line| {
                        const line = std.mem.trim(u8, raw_line, " \t\r");
                        if (!starts(line, "P ")) continue;
                        const fname = std.mem.trim(u8, line[2..], " \t");
                        if (!std.mem.endsWith(u8, fname, ".pack")) continue;
                        const stem = fname[0 .. fname.len - 5];
                        if (std.mem.indexOfAny(u8, stem, "/\\") != null) continue;
                        try self.remote_packs.append(a, .{
                            .objects_url = obj_base,
                            .name = try a.dupe(u8, stem),
                        });
                    }
                }
            } else |_| {}

            // Load http-alternates, falling back to alternates only if http-alternates is absent.
            if (self.objects_urls.items.len < 8) {
                for ([_]Str{ "http-alternates", "alternates" }) |alt_file| {
                    if (self.client.send("GET", fmt(c, "{s}/info/{s}", .{ obj_base, alt_file }), null, &.{}, null, true)) |res| {
                        if (res.status == 200) {
                            var lines = std.mem.splitScalar(u8, res.body, '\n');
                            while (lines.next()) |raw_line| {
                                const line = std.mem.trim(u8, raw_line, " \t\r");
                                if (line.len == 0 or line[0] == '#') continue;
                                const resolved = resolveAlternateUrl(c, obj_base, line) orelse continue;
                                const display_root = if (std.mem.endsWith(u8, resolved, "/objects"))
                                    resolved[0 .. resolved.len - "/objects".len]
                                else
                                    resolved;
                                if (!self.client.allow_alternates) {
                                    c.err.print("warning: alternate disabled by http.followRedirects: {s}/\n", .{display_root}) catch {};
                                    continue;
                                }
                                var dup = false;
                                for (self.objects_urls.items) |existing| {
                                    if (eq(existing, resolved)) {
                                        dup = true;
                                        break;
                                    }
                                }
                                if (!dup and self.objects_urls.items.len < 8) {
                                    c.err.print("warning: adding alternate object store: {s}/\n", .{display_root}) catch {};
                                    try self.objects_urls.append(a, resolved);
                                }
                            }
                            break;
                        }
                    } else |_| {}
                }
            }
        }
    }

    fn resolveAlternateUrl(c: *Ctx, obj_base: Str, line: Str) ?Str {
        if (starts(line, "http://") or starts(line, "https://")) {
            return std.mem.trimEnd(u8, line, "/");
        }
        // Relative path from obj_base (e.g. "../../other.git/objects")
        const base_uri = std.Uri.parse(fmt(c, "{s}/", .{obj_base})) catch return null;
        var buf = c.gpa.alloc(u8, @max(line.len + 1024, 4096)) catch return null;
        @memcpy(buf[0..line.len], line);
        const next = base_uri.resolveInPlace(line.len, &buf) catch return null;
        const out = fmt(c, "{f}", .{next});
        return std.mem.trimEnd(u8, out, "/");
    }

    fn recordObject(self: *Fetcher, id: Oid, obj: o.Object) !void {
        const gop = try self.objects.getOrPut(self.c.gpa, id);
        if (!gop.found_existing) {
            gop.value_ptr.* = obj;
            try self.order.append(self.c.gpa, id);
        }
    }

    fn tryFetchLooseFrom(self: *Fetcher, id: Oid, start_idx: usize) !?o.Object {
        const c = self.c;
        const a = c.gpa;
        const h = hex(c, id);
        for (self.objects_urls.items[start_idx..]) |obj_base| {
            const url = fmt(c, "{s}/{s}/{s}", .{ obj_base, h[0..2], h[2..] });
            const res = try self.client.send("GET", url, null, &.{}, null, true);
            if (res.status == 404) continue;
            if (res.status != 200) return error.HttpFailure;
            const obj = try o.inflate(a, res.body);
            const actual = o.hash(self.algo, obj.kind, obj.data);
            if (!actual.eql(id)) return error.HashMismatch;
            try self.recordObject(id, obj);
            return obj;
        }
        return null;
    }

    fn tryFetchLoose(self: *Fetcher, id: Oid) !?o.Object {
        return self.tryFetchLooseFrom(id, 0);
    }

    fn tryFetchFromPacks(self: *Fetcher, id: Oid) !?o.Object {
        const c = self.c;
        const a = c.gpa;
        try self.loadPacksAndAlternates();
        for (self.remote_packs.items) |*rp| {
            if (!rp.idx_loaded) {
                rp.idx_loaded = true;
                const idx_url = fmt(c, "{s}/pack/{s}.idx", .{ rp.objects_url, rp.name });
                const res = self.client.send("GET", idx_url, null, &.{}, null, true) catch continue;
                if (res.status != 200) continue;
                rp.idx = pack_index.parse(a, self.algo, res.body) catch continue;
            }
            const idx = rp.idx orelse continue;
            _ = idx.offsetOf(id) catch continue;

            if (!rp.pack_loaded) {
                rp.pack_loaded = true;
                const pack_url = fmt(c, "{s}/pack/{s}.pack", .{ rp.objects_url, rp.name });
                const res = try self.client.send("GET", pack_url, null, &.{}, null, true);
                if (res.status != 200) return error.HttpFailure;
                const p = try pack.decode(a, self.algo, res.body);
                try idx.verify(p);
                var cache: pack_cache.Cache = .{};
                defer cache.clear();
                for (p.entries, 0..) |e, i| {
                    if (self.objects.contains(e.id)) continue;
                    const raw = try p.read(&cache, i);
                    const duped: o.Object = .{ .kind = raw.kind, .data = try a.dupe(u8, raw.data) };
                    raw.deinit(std.heap.smp_allocator);
                    try self.recordObject(e.id, duped);
                }
            }
            if (self.objects.get(id)) |obj| return obj;
        }
        return null;
    }

    pub fn fetchObject(self: *Fetcher, id: Oid) !o.Object {
        if (self.objects.get(id)) |obj| return obj;
        // If we already loaded packs, check loaded indexes first before doing a 404 loose GET.
        if (self.packs_loaded) {
            if (try self.tryFetchFromPacks(id)) |obj| return obj;
        }
        const prev_urls = self.objects_urls.items.len;
        if (try self.tryFetchLoose(id)) |obj| return obj;
        if (try self.tryFetchFromPacks(id)) |obj| return obj;
        if (self.objects_urls.items.len > prev_urls) {
            if (try self.tryFetchLooseFrom(id, prev_urls)) |obj| return obj;
        }
        return error.ObjectNotFound;
    }

    /// Fetch a specific packfile by hash (for `git http-fetch --packfile=<hash>`),
    /// returning the verified raw pack bytes.
    pub fn fetchRawPackByHash(self: *Fetcher, pack_hash: Str) ![]u8 {
        const c = self.c;
        const a = c.gpa;
        const obj_base = self.objects_urls.items[0];
        const idx_url = fmt(c, "{s}/pack/pack-{s}.idx", .{ obj_base, pack_hash });
        const idx_res = try self.client.send("GET", idx_url, null, &.{}, null, true);
        const pack_url = fmt(c, "{s}/pack/pack-{s}.pack", .{ obj_base, pack_hash });
        const pack_res = try self.client.send("GET", pack_url, null, &.{}, null, true);
        if (pack_res.status != 200) return error.HttpFailure;
        const p = try pack.decode(a, self.algo, pack_res.body);
        if (idx_res.status == 200) {
            const idx = try pack_index.parse(a, self.algo, idx_res.body);
            try idx.verify(p);
        }
        return pack_res.body;
    }

    /// Walk the object graph from `wants`, stopping at `haves` (and local repo objects if provided).
    pub fn walk(self: *Fetcher, wants: []const Oid, haves: []const Oid, fetch_trees: bool, fetch_commits: bool) !void {
        const a = self.c.gpa;
        for (haves) |h| try self.visited.put(a, h, {});
        var stack: std.ArrayList(Oid) = .empty;
        for (wants) |w| try stack.append(a, w);

        while (stack.pop()) |id| {
            if ((try self.visited.getOrPut(a, id)).found_existing) continue;
            if (self.local_repo) |r| {
                if (r.hasObject(&id)) continue;
            }
            const obj = try self.fetchObject(id);
            switch (obj.kind) {
                .blob => {},
                .tree => {
                    if (!fetch_trees) continue;
                    try tree.validate(self.algo, obj.data);
                    var it = tree.iterate(self.algo, obj.data);
                    while (try it.next()) |e| {
                        if (e.mode == 0o160000) continue; // gitlink
                        if (!self.visited.contains(e.oid)) try stack.append(a, e.oid);
                    }
                },
                .commit => {
                    try commit.validateCommit(self.algo, obj.data);
                    var lines = std.mem.splitScalar(u8, obj.data, '\n');
                    if (lines.next()) |tree_line| {
                        if (fetch_trees and starts(tree_line, "tree ")) {
                            const tid = try Oid.parseHex(self.algo, tree_line[5..]);
                            if (!self.visited.contains(tid)) try stack.append(a, tid);
                        }
                    }
                    if (fetch_commits) {
                        while (lines.next()) |l| {
                            if (!starts(l, "parent ")) break;
                            const pid = try Oid.parseHex(self.algo, l[7..]);
                            if (!self.visited.contains(pid)) try stack.append(a, pid);
                        }
                    }
                },
                .tag => {
                    try commit.validateTag(self.algo, obj.data);
                    var lines = std.mem.splitScalar(u8, obj.data, '\n');
                    if (lines.next()) |obj_line| {
                        if (starts(obj_line, "object ")) {
                            const tid = try Oid.parseHex(self.algo, obj_line[7..]);
                            if (!self.visited.contains(tid)) try stack.append(a, tid);
                        }
                    }
                },
            }
        }
    }

    /// Encode all fetched objects into a valid PACK v2 stream in memory.
    pub fn buildPack(self: *const Fetcher) ![]u8 {
        const a = self.c.gpa;
        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        try w.writeAll("PACK\x00\x00\x00\x02");
        try w.writeInt(u32, std.math.cast(u32, self.order.items.len) orelse return error.TooLarge, .big);

        for (self.order.items) |id| {
            const obj = self.objects.get(id).?;
            const kind: u8 = switch (obj.kind) {
                .commit => 1,
                .tree => 2,
                .blob => 3,
                .tag => 4,
            };
            var hdr_list: std.ArrayList(u8) = .empty;
            var b: u8 = (kind << 4) | @as(u8, @intCast(obj.data.len & 15));
            if (obj.data.len >= 16) b |= 128;
            try hdr_list.append(a, b);
            if (obj.data.len >= 16) try delta.putSize(a, &hdr_list, obj.data.len >> 4);
            try w.writeAll(hdr_list.items);

            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var compressor = try std.compress.flate.Compress.init(w, &window, .zlib, .default);
            try compressor.writer.writeAll(obj.data);
            try compressor.finish();
        }
        const sum = pack.checksum(self.algo, out.written());
        try w.writeAll(sum.bytes());
        return out.written();
    }

    /// Build a side-band-64k pkt-line response (`NAK\n` + pack chunks + flush `0000`).
    pub fn writeSidebandResponse(self: *const Fetcher, w: *std.Io.Writer) !void {
        const pack_bytes = try self.buildPack();
        try pkt.write(w, "NAK\n");
        var pos: usize = 0;
        const max_chunk: usize = 65500;
        while (pos < pack_bytes.len) {
            const n = @min(max_chunk, pack_bytes.len - pos);
            var chunk = try self.c.gpa.alloc(u8, n + 1);
            chunk[0] = 1; // side-band channel 1 (pack data)
            @memcpy(chunk[1..], pack_bytes[pos .. pos + n]);
            try pkt.write(w, chunk);
            pos += n;
        }
        try pkt.control(w, .flush);
    }
};
