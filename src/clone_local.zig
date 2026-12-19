//! Reuse a complete local pack instead of inflating and recompressing it
//! through upload-pack. Ref advertisement and installation stay unchanged.
const std = @import("std");
const Remote = @import("cmd_transport.zig").Remote;
const Repo = @import("repo.zig").Repo;
const Oid = @import("object.zig").Oid;
const Source = @import("pack_stream.zig").Source;
const Pack = @import("pack.zig").Pack;
const t = @import("transport.zig");

/// Pass a path only for plain local clones using the built-in upload-pack.
/// The caller owns the returned pack's source until installDepth finishes.
pub fn download(remote: *Remote, repo: *const Repo, wants: []const Oid, local_path: ?[]const u8) !?Pack {
    if (local_path) |path| {
        if (remote.bundle == null and remote.depth == 0 and wants.len != 0) {
            if (try reuse(repo, path, wants)) |p| {
                errdefer p.source.close();
                // End the existing upload-pack session with an empty request.
                _ = try remote.download(repo, &.{});
                return p;
            }
        }
    }
    const src = try remote.download(repo, wants) orelse return null;
    errdefer src.close();
    return try src.scan(repo.gpa, repo.pack_cache.bases.limit);
}

fn reuse(repo: *const Repo, path: []const u8, wants: []const Oid) !?Pack {
    const io = repo.io;
    const no_links: std.Io.Dir.OpenOptions = .{ .follow_symlinks = false };
    var root = std.Io.Dir.cwd().openDir(io, path, no_links) catch return null;
    defer root.close(io);
    var git = root.openDir(io, ".git", no_links) catch |err| switch (err) {
        error.FileNotFound => root,
        else => return null,
    };
    defer if (git.handle != root.handle) git.close(io);
    var objects = git.openDir(io, "objects", no_links) catch return null;
    defer objects.close(io);
    var dir = objects.openDir(io, "pack", .{ .iterate = true, .follow_symlinks = false }) catch return null;
    defer dir.close(io);

    var iter = dir.iterate();
    var name: ?[]const u8 = null;
    while (try iter.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".pack")) continue;
        if (name != null or entry.kind != .file) return null;
        name = try repo.gpa.dupe(u8, entry.name);
    }
    const filename = name orelse return null;
    const file = dir.openFile(io, filename, .{ .follow_symlinks = false }) catch return null;
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return null;

    // Validate a private snapshot, never a mutable source path or hard link.
    const src: Source = .{ .file = file, .io = io, .algo = repo.algo };
    const snapshot = try Source.spool(io, repo.commonDir(), repo.algo);
    var retained = false;
    defer if (!retained) snapshot.close();
    var buf: [65536]u8 = undefined;
    var writer = snapshot.file.writer(io, &buf);
    try src.copy(&writer.interface);
    try writer.interface.flush();
    const p = try snapshot.scan(repo.gpa, repo.pack_cache.bases.limit);

    // A pack containing extra history (including hidden refs) or lacking
    // loose objects is not a substitute for the negotiated transfer.
    var graph: t.Graph = .{ .repo = repo, .incoming = &p };
    defer graph.seen.deinit(repo.gpa);
    graph.walk(wants, false, null) catch |err| switch (err) {
        error.MissingObject => return null,
        else => return err,
    };
    if (graph.seen.count() != p.entries.len) return null;
    retained = true;
    return p;
}
