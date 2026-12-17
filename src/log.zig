//! Loose commit records and revision sets. The command arena owns parsed
//! headers, nodes and the slices pointing into inflated object payloads.
const std = @import("std");
const mem = std.mem;
const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;
const Ident = @import("commit.zig").Ident;
const Str = []const u8;

pub fn identity(line: Str) !Ident {
    const start = mem.indexOfScalar(u8, line, '<') orelse return error.BadIdent;
    const end = mem.indexOfScalarPos(u8, line, start, '>') orelse return error.BadIdent;
    return .{ .name = mem.trimEnd(u8, line[0..start], " "), .email = line[start + 1 .. end], .date = mem.trimStart(u8, line[end + 1 ..], " ") };
}

pub const Record = struct {
    oid: Oid,
    tree: Oid,
    parents: []const Oid,
    author: Ident,
    committer: Ident,
    time: u64,
    headers: Str,
    message: Str,

    pub fn read(r: *const Repo, oid: Oid) !Record {
        const obj = try r.readObject(&oid);
        if (obj.kind != .commit) return error.NotCommit;
        const end = mem.indexOf(u8, obj.data, "\n\n") orelse return error.BadCommit;
        var lines = mem.tokenizeScalar(u8, obj.data[0..end], '\n');
        const tree = lines.next() orelse return error.BadCommit;
        if (!mem.startsWith(u8, tree, "tree ")) return error.BadCommit;
        var parents: std.ArrayList(Oid) = .empty;
        var author: ?Ident = null;
        var committer: ?Ident = null;
        while (lines.next()) |line| {
            if (mem.startsWith(u8, line, "parent ")) try parents.append(r.gpa, try Oid.parseHex(r.algo, line[7..]));
            if (mem.startsWith(u8, line, "author ")) author = try identity(line[7..]);
            if (mem.startsWith(u8, line, "committer ")) committer = try identity(line[10..]);
        }
        const who = committer orelse return error.BadCommit;
        const space = mem.indexOfScalar(u8, who.date, ' ') orelse return error.BadCommit;
        return .{
            .oid = oid,
            .tree = try Oid.parseHex(r.algo, tree[5..]),
            .parents = parents.items,
            .author = author orelse return error.BadCommit,
            .committer = who,
            .time = try std.fmt.parseInt(u64, who.date[0..space], 10),
            .headers = obj.data[0..end],
            .message = obj.data[end + 2 ..],
        };
    }
};

pub const Message = struct {
    subject: Str,
    title: Str,
    body: Str,

    pub fn parse(a: mem.Allocator, message: Str) !Message {
        var it = mem.splitScalar(u8, message, '\n');
        var out: std.Io.Writer.Allocating = .init(a);
        var start: ?usize = null;
        var end: usize = 0;
        while (it.next()) |line| {
            const text = mem.trimEnd(u8, line, " \r\t");
            if (text.len == 0) {
                if (start != null) break;
                continue;
            }
            if (start == null) start = line.ptr - message.ptr else try out.writer.writeByte(' ');
            try out.writer.writeAll(text);
            end = line.ptr - message.ptr + text.len;
        }
        var body: Str = "";
        while (it.next()) |line| {
            if (mem.trim(u8, line, " \r\t").len == 0) continue;
            body = message[line.ptr - message.ptr ..];
            break;
        }
        return .{ .subject = out.written(), .title = message[start orelse 0 .. end], .body = body };
    }
};

pub const Order = enum { normal, date, topo };
pub const Options = struct {
    order: Order = .normal,
    first_parent: bool = false,
    merges: ?bool = null,
    skip: usize = 0,
    limit: usize = std.math.maxInt(usize),
    reverse: bool = false,
};

const Node = struct {
    record: Record,
    excluded: bool = false,
    seen: bool = false,
    children: usize = 0,
    serial: usize = 0,

    fn priority(order: Order, l: *Node, r: *Node) std.math.Order {
        if (order == .topo) return std.math.order(r.serial, l.serial);
        if (l.record.time != r.record.time) return std.math.order(r.record.time, l.record.time);
        return std.math.order(l.serial, r.serial);
    }
};

pub const Walker = struct {
    repo: *const Repo,
    nodes: std.StringHashMapUnmanaged(*Node) = .empty,
    tips: std.ArrayList(*Node) = .empty,

    fn node(w: *Walker, id: Oid) !*Node {
        if (w.nodes.get(id.bytes())) |n| return n;
        const n = try w.repo.gpa.create(Node);
        n.* = .{ .record = try Record.read(w.repo, id) };
        try w.nodes.put(w.repo.gpa, n.record.oid.bytes(), n);
        return n;
    }

    pub fn include(w: *Walker, oid: Oid) !void {
        try w.tips.append(w.repo.gpa, try w.node(oid));
    }

    // Negative tips always exclude all parents, even with --first-parent.
    pub fn exclude(w: *Walker, oid: Oid) !void {
        var stack: std.ArrayList(Oid) = .empty;
        try stack.append(w.repo.gpa, oid);
        while (stack.pop()) |id| {
            const n = try w.node(id);
            if (n.excluded) continue;
            n.excluded = true;
            try stack.appendSlice(w.repo.gpa, n.record.parents);
        }
    }

    fn parents(n: *Node, opts: Options) []const Oid {
        const p = n.record.parents;
        return if (opts.first_parent and p.len > 1) p[0..1] else p;
    }

    pub fn walk(w: *Walker, opts: Options) ![]*const Record {
        const a = w.repo.gpa;
        var queue = std.PriorityQueue(*Node, Order, Node.priority).initContext(.normal);
        var serial: usize = 0;
        for (w.tips.items) |tip| {
            if (tip.excluded or tip.seen) continue;
            tip.seen = true;
            tip.serial = serial;
            serial += 1;
            try queue.push(a, tip);
        }
        // Date and topo order release parents only after the last child.
        // In topo mode use a stack, pushing the latest tip last, so a side
        // branch stays together until it joins the rest of the history.
        if (opts.order != .normal) {
            var graph: std.ArrayList(*Node) = .empty;
            while (queue.pop()) |n| {
                try graph.append(a, n);
                for (parents(n, opts)) |id| {
                    const p = try w.node(id);
                    if (p.excluded) continue;
                    p.children += 1;
                    if (p.seen) continue;
                    p.seen = true;
                    p.serial = serial;
                    serial += 1;
                    try queue.push(a, p);
                }
            }
            queue.context = opts.order;
            if (opts.order == .topo) mem.reverse(*Node, graph.items);
            for (graph.items) |n| if (n.children == 0) {
                n.serial = serial;
                serial += 1;
                try queue.push(a, n);
            };
        }
        var result: std.ArrayList(*const Record) = .empty;
        var skip = opts.skip;
        while (result.items.len < opts.limit) {
            const n = queue.pop() orelse break;
            if (opts.merges == null or opts.merges.? == (n.record.parents.len > 1)) {
                if (skip != 0) skip -= 1 else try result.append(a, &n.record);
                if (result.items.len == opts.limit) break;
            }
            for (parents(n, opts)) |id| {
                const p = try w.node(id);
                if (p.excluded) continue;
                if (opts.order == .normal) {
                    if (p.seen) continue;
                    p.seen = true;
                } else {
                    p.children -= 1;
                    if (p.children != 0) continue;
                }
                p.serial = serial;
                serial += 1;
                try queue.push(a, p);
            }
        }
        if (opts.reverse) mem.reverse(*const Record, result.items);
        return result.items;
    }
};
