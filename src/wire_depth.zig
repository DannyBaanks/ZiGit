//! Absolute depth. Traverse commits breadth first, so a merge parent
//! reachable by two paths is cut only at its shortest distance.
const std = @import("std");
const t = @import("transport.zig");
const pkt = @import("pktline.zig");
const Oid = @import("object.zig").Oid;
const Repo = @import("repo.zig").Repo;
const Ctx = @import("main.zig").Ctx;
pub const Set = std.AutoArrayHashMapUnmanaged(Oid, void);

pub fn boundary(r: *const Repo, wants: []const Oid, depth: u31) !Set {
    var cuts: Set = .empty;
    if (depth == 0) return cuts;
    var queue: Set = .empty;
    for (wants) |id| {
        const tip = @import("refs.zig").peel(r, id, .commit) catch |e| if (e == error.WrongType) continue else return e;
        try queue.put(r.gpa, tip, {});
    }
    var first: usize = 0;
    var level: u31 = 1;
    while (first < queue.count()) : (level += 1) {
        const end = queue.count();
        while (first < end) : (first += 1) {
            const id = queue.keys()[first];
            if (level == depth) {
                try cuts.put(r.gpa, id, {});
                continue;
            }
            const rec = try @import("log.zig").Record.read(r, id);
            for (rec.parents) |parent| try queue.put(r.gpa, parent, {});
        }
    }
    return cuts;
}

pub fn advertise(c: *Ctx, cuts: *const Set, v2: bool) !void {
    if (v2) try pkt.write(c.out, "shallow-info\n");
    for (cuts.keys()) |id| try pkt.write(c.out, t.fmt(c, "shallow {x}\n", .{id.bytes()}));
    try pkt.control(c.out, if (v2) .delim else .flush);
    try c.out.flush();
}

pub fn read(remote: anytype) !void {
    while (true) {
        const p = try pkt.read(remote.in.r, &remote.in.buf);
        if (p == .flush and !remote.v2 or p == .delim and remote.v2) break;
        if (p != .data or !t.starts(p.data, "shallow ")) return error.InvalidShallow;
        const id = try Oid.parseHex(remote.algo, std.mem.trimEnd(u8, p.data[8..], "\n"));
        try remote.cuts.put(remote.c.gpa, id, {});
    }
}
