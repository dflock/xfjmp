const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const core = b.addModule("core", .{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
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

    const test_step = b.step("test", "Run unit tests");
    const core_tests = b.addTest(.{ .root_module = core });
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
    const exe_tests = b.addTest(.{ .root_module = exe_mod });
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);

    b.getInstallStep().dependOn(&b.addInstallFile(b.path("data/xfjmp.desktop"), "share/xfjmp/xfjmp.desktop").step);
}
