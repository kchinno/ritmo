const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const clap = b.dependency("clap", .{
        .target = target,
        .optimize = optimize,
    });
    const xev = b.dependency("libxev", .{
        .target = target,
        .optimize = optimize,
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_mod.addCSourceFile(.{
        .file = b.path("src/c/hdr_histogram.c"),
        .flags = &.{ "-std=c99", "-Wno-unused-result" },
    });
    exe_mod.addIncludePath(b.path("src/c"));
    exe_mod.addImport("clap", clap.module("clap"));
    exe_mod.addImport("xev", xev.module("xev"));

    const exe = b.addExecutable(.{
        .name = "ritmo",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run ritmo");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addCSourceFile(.{
        .file = b.path("src/c/hdr_histogram.c"),
        .flags = &.{ "-std=c99", "-Wno-unused-result" },
    });
    test_mod.addIncludePath(b.path("src/c"));
    test_mod.addImport("clap", clap.module("clap"));
    test_mod.addImport("xev", xev.module("xev"));

    const tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
