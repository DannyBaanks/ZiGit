const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{ .name = "zigit", .root_module = mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run zigit").dependOn(&run.step);

    const unit = b.addTest(.{ .root_module = mod });
    b.step("test", "Unit tests").dependOn(&b.addRunArtifact(unit).step);

    const diff = b.addSystemCommand(&.{ "bash", "tests/diff.sh" });
    diff.addArtifactArg(exe);
    diff.has_side_effects = true;
    diff.stdio = .inherit;
    b.step("diff", "Differential suite against system git").dependOn(&diff.step);
}
