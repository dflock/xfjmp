const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Debug symbols make the client slower to load.
    const strip = b.option(bool, "strip", "Leave out debug symbols (default: except in Debug)") orelse (optimize != .debug);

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

    const exe_mod = exeModule(b, target, optimize, strip, core, c);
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
        .optimize = .ReleaseSafe,
    });
    const bench_c = c.createModule();
    const bench_apps = b.createModule(.{
        .root_source_file = b.path("src/apps.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .imports = &.{
            .{ .name = "core", .module = bench_core },
            .{ .name = "c", .module = bench_c },
        },
    });
    const bench = b.addExecutable(.{ .name = "xfjmp-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("perf/bench.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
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

    // These need an X server to run in, and take a while.
    const integration_step = b.step("integration", "Run the integration tests");
    const integration = b.addSystemCommand(&.{"/usr/bin/python3"});
    integration.addFileArg(b.path("test/integration.py"));
    integration.addArtifactArg(exe);
    integration.addPassthruArgs();
    integration.has_side_effects = true;
    integration_step.dependOn(&integration.step);

    // As xfjmp ships, but with symbols.
    const symbols_exe = b.addExecutable(.{
        .name = "xfjmp",
        .root_module = exeModule(b, target, .ReleaseSafe, false, bench_core, c),
    });
    const valgrind_step = b.step("valgrind", "Run the integration tests under Valgrind");
    const valgrind = b.addSystemCommand(&.{"/usr/bin/python3"});
    valgrind.addFileArg(b.path("test/integration.py"));
    valgrind.addArtifactArg(symbols_exe);
    valgrind.addArg("--valgrind");
    valgrind.addPassthruArgs();
    valgrind.has_side_effects = true;
    valgrind_step.dependOn(&valgrind.step);

    const test_step = b.step("test", "Run unit tests");
    const core_tests = b.addTest(.{ .root_module = core });
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
    // Apart from the rest, whose tests have nothing to fuzz.
    const fuzz_step = b.step("fuzz", "Fuzz the core; needs --fuzz=<iterations>");
    // Only LLVM adds the coverage tracking that guides the fuzzer.
    const fuzz_tests = b.addTest(.{ .root_module = core, .use_llvm = true });
    fuzz_step.dependOn(&b.addRunArtifact(fuzz_tests).step);
    const exe_tests = b.addTest(.{ .root_module = exe_mod });
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);

    b.getInstallStep().dependOn(&b.addInstallFile(b.path("data/xfjmp.desktop"), "share/xfjmp/xfjmp.desktop").step);
}

fn exeModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    strip: bool,
    core: *std.Build.Module,
    c: *std.Build.Step.TranslateC,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .imports = &.{
            .{ .name = "core", .module = core },
            .{ .name = "c", .module = c.createModule() },
        },
    });
    for ([_][]const u8{ "x11", "xft", "xrandr", "fontconfig" }) |lib| {
        mod.linkSystemLibrary(lib, .{});
    }
    return mod;
}
