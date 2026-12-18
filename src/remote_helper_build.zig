//! Build/install standalone helpers without modifying the shared dispatcher.
//! From the checkout root run
//! zig build --build-file src/remote_helper_build.zig --prefix "$PWD/zig-out"
const std = @import("std");

pub fn build(b: *std.Build) void {
    const exe = b.addExecutable(.{
        .name = "remote-helper",
        .root_module = b.createModule(.{
            .root_source_file = b.path("remote_helper.zig"),
            .target = b.standardTargetOptions(.{}),
            .optimize = b.standardOptimizeOption(.{}),
        }),
    });
    const install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install.step);
    for (@import("remote_helper.zig").names) |name| {
        const path = b.getInstallPath(.bin, b.fmt("git-{s}", .{name}));
        const link = b.addSystemCommand(&.{ "ln", "-sfn", "remote-helper", path });
        link.step.dependOn(&install.step);
        b.getInstallStep().dependOn(&link.step);
    }
}
