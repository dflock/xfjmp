const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The core runs on every key press, so a small build still makes it fast.
    const core = b.addModule("core", .{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = if (optimize == .small) .fast else optimize,
    });

    const c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    c.addSystemIncludePath(.{ .cwd_relative = "/usr/include/freetype2" });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "core", .module = core },
            .{ .name = "c", .module = c.createModule() },
        },
    });
    for ([_][]const u8{ "x11", "xft", "xrandr", "fontconfig" }) |lib| {
        exe_mod.linkSystemLibrary(lib, .{});
    }

    const exe = b.addExecutable(.{ .name = "xfjmp", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run xfjmp");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    // Benchmarks build the way xfjmp ships, whatever the -Doptimize setting.
    const bench_core = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    const bench_c = c.createModule();
    const bench_apps = b.createModule(.{
        .root_source_file = b.path("src/apps.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "core", .module = bench_core },
            .{ .name = "c", .module = bench_c },
        },
    });
    const bench = b.addExecutable(.{ .name = "xfjmp-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("perf/bench.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .link_libc = true,
        .imports = &.{
            .{ .name = "core", .module = bench_core },
            .{ .name = "apps", .module = bench_apps },
            .{ .name = "c", .module = bench_c },
        },
    }) });
    const bench_build = b.step("bench-build", "Build the micro-benchmarks");
    bench_build.dependOn(&b.addInstallArtifact(bench, .{}).step);
    const bench_step = b.step("bench", "Run the micro-benchmarks");
    bench_step.dependOn(&b.addRunArtifact(bench).step);

    const test_step = b.step("test", "Run unit tests");
    const core_tests = b.addTest(.{ .root_module = core });
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
    const exe_tests = b.addTest(.{ .root_module = exe_mod });
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);

    b.getInstallStep().dependOn(&b.addInstallFile(b.path("data/xfjmp.desktop"), "share/xfjmp/xfjmp.desktop").step);
}
