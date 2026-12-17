const std = @import("std");
const ci = @import("cmd_index.zig");
const patch = @import("patch.zig");
const plural = @import("patch_match.zig").plural;
const Str = []const u8;
const Writer = std.Io.Writer;
const Ctx = @import("main.zig").Ctx;

pub const Options = struct {
    stat: bool = false,
    num: bool = false,
    summary: bool = false,
    nul: bool = false,
    pub fn show(o: Options, c: *Ctx, files: []const patch.File, quote: bool) !void {
        const w = c.out;
        if (o.stat) {
            var width: usize = 0;
            var max: usize = 0;
            var adds: usize = 0;
            var dels: usize = 0;
            var names: std.ArrayList(Str) = .empty;
            for (files) |f| {
                var buf: Writer.Allocating = .init(c.gpa);
                try ci.quoted(&buf.writer, f.path(), quote);
                try names.append(c.gpa, buf.written());
                width = @max(width, buf.written().len);
                adds += f.added;
                dels += f.removed;
                max = @max(max, f.added + f.removed);
            }
            width = @min(50, width);
            const scale = 70 - width;
            for (files, names.items) |f, name| {
                var label = name;
                if (name.len > width) {
                    const rest = name[name.len - width + 3 ..];
                    label = try std.mem.concat(c.gpa, u8, &.{ "...", rest[std.mem.indexOfScalar(u8, rest, '/') orelse 0 ..] });
                }
                try w.writeByte(' ');
                try w.writeAll(label);
                try w.splatByteAll(' ', width - label.len);
                if (f.binary) {
                    try w.writeAll(" |  Bin\n");
                    continue;
                }
                const sum = f.added + f.removed;
                try w.print(" | {d:4} ", .{sum});
                var plus = f.added;
                var minus = f.removed;
                if (max > scale) {
                    plus = (plus * scale + max / 2) / max;
                    minus = (sum * scale + max / 2) / max - plus;
                }
                try w.splatByteAll('+', plus);
                try w.splatByteAll('-', minus);
                try w.writeByte('\n');
            }
            try w.print(" {d} file{s} changed", .{ files.len, plural(files.len) });
            if (adds != 0 or (dels == 0 and files.len > 0)) try w.print(", {d} insertion{s}(+)", .{ adds, plural(adds) });
            if (dels != 0 or (adds == 0 and files.len > 0)) try w.print(", {d} deletion{s}(-)", .{ dels, plural(dels) });
            try w.writeByte('\n');
        }
        if (o.num) for (files) |f| {
            if (f.binary) try w.writeAll("-\t-\t") else try w.print("{d}\t{d}\t", .{ f.added, f.removed });
            if (o.nul) try w.writeAll(f.path()) else try ci.quoted(w, f.path(), quote);
            try w.writeByte(if (o.nul) 0 else '\n');
        };
        if (o.summary) for (files) |f| {
            if (f.create or f.delete) {
                const mode = if (f.create) f.new_mode else f.old_mode;
                try w.print(" {s}", .{if (f.create) "create" else "delete"});
                if (mode != 0) try w.print(" mode {o}", .{mode});
                try w.print(" {s}\n", .{f.path()});
            } else {
                if (f.rename or f.copy) {
                    var prefix: usize = 0;
                    for (0..@min(f.old.len, f.new.len)) |i| {
                        if (f.old[i] != f.new[i]) break;
                        if (f.old[i] == '/') prefix = i + 1;
                    }
                    try w.print(" {s} {s}{s}{s} => {s}{s} ({s})\n", .{ if (f.copy) "copy" else "rename", f.old[0..prefix], if (prefix > 0) "{" else "", f.old[prefix..], f.new[prefix..], if (prefix > 0) "}" else "", if (f.score.len == 0) "0%" else f.score });
                } else if (f.rewrite) try w.print(" rewrite {s} ({s})\n", .{ f.path(), f.score });
                if (f.old_mode != f.new_mode) try w.print(" mode change {o} => {o} {s}\n", .{ f.old_mode, f.new_mode, f.path() });
            }
        };
    }
};
