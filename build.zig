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

    // Long deterministic fuzz pass of the object reader: zig build fuzz -Dfuzz-iters=N -Dfuzz-seed=S
    const opts = b.addOptions();
    opts.addOption(u64, "iters", b.option(u64, "fuzz-iters", "Fuzz iterations per hash algorithm") orelse 200_000);
    opts.addOption(u64, "seed", b.option(u64, "fuzz-seed", "Fuzz PRNG seed") orelse 0x5eed_2a17);
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzz_main.zig"),
        .target = target,
        .optimize = if (optimize == .Debug) .ReleaseSafe else optimize,
    });
    fuzz_mod.addOptions("fuzz_options", opts);
    const fuzz_exe = b.addExecutable(.{ .name = "zigit-fuzz", .root_module = fuzz_mod });
    b.step("fuzz", "Long deterministic fuzz of the object reader").dependOn(&b.addRunArtifact(fuzz_exe).step);

    const diff = b.addSystemCommand(&.{ "bash", "tests/diff.sh" });
    diff.addArtifactArg(exe);
    diff.has_side_effects = true;
    diff.stdio = .inherit;
    b.step("diff", "Differential suite against system git").dependOn(&diff.step);

    for ([_][]const u8{ "selfhost", "bench" }) |name| {
        const script = b.addSystemCommand(&.{ "bash", b.fmt("tests/{s}.sh", .{name}) });
        script.addArtifactArg(exe);
        if (b.args) |args| script.addArgs(args);
        script.has_side_effects = true;
        script.stdio = .inherit;
        b.step(name, if (std.mem.eql(u8, name, "bench")) "Benchmark against Git" else "Exercise local repository histories").dependOn(&script.step);
    }

    const tls = b.addSystemCommand(&.{ "bash", "tests/tls.sh" });
    tls.addArtifactArg(exe);
    tls.has_side_effects = true;
    tls.stdio = .inherit;
    b.step("tls", "HTTPS against a local TLS server, with git as the oracle").dependOn(&tls.step);

    const faults = b.addSystemCommand(&.{ "bash", "tests/faults.sh" });
    faults.addArtifactArg(exe);
    faults.has_side_effects = true;
    faults.stdio = .inherit;
    b.step("faults", "Object writes under injected system call failures (strace)").dependOn(&faults.step);

    const upstream = b.addSystemCommand(&.{ "bash", "tests/upstream/run.sh" });
    upstream.addArtifactArg(exe);
    if (b.args) |args| upstream.addArgs(args);
    upstream.has_side_effects = true;
    upstream.stdio = .inherit;
    b.step("upstream", "Run the listed Git v2.43.0 upstream test scripts").dependOn(&upstream.step);
}
