const std = @import("std");

const app_version = "0.1.0";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Tripwire-style: when false, timing calls compile to inline no-ops.
    // Defaults on for Debug, off for release (including --release=small installs).
    const timing = b.option(bool, "timing", "Compile in wall-clock timing to stderr") orelse (optimize == .Debug);

    const build_options = b.addOptions();
    build_options.addOption(bool, "timing", timing);

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    });
    root_module.addOptions("build_options", build_options);

    const exe = b.addExecutable(.{
        .name = "d",
        .root_module = root_module,
        .version = std.SemanticVersion.parse(app_version) catch unreachable,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run d");
    run_step.dependOn(&run_cmd.step);

    // Always compile timing into tests so the enabled path stays covered.
    const test_options = b.addOptions();
    test_options.addOption(bool, "timing", true);
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    });
    test_module.addOptions("build_options", test_options);

    const unit_tests = b.addTest(.{
        .root_module = test_module,
        // The suite launches Git subprocesses, which can hold the default
        // server-mode test runner's stdio pipes open. Use its simple mode.
        .test_runner = .{
            .path = .{ .cwd_relative = b.pathResolve(&.{
                b.graph.zig_lib_directory.path.?,
                "compiler/test_runner.zig",
            }) },
            .mode = .simple,
        },
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    const fmt = b.addFmt(.{
        .paths = &.{ "build.zig", "build.zig.zon", "src" },
        .check = true,
    });
    const fmt_step = b.step("fmt", "Check formatting");
    fmt_step.dependOn(&fmt.step);
}
