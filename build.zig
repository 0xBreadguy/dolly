const std = @import("std");
const kiln_build = @import("kiln");

const Manifest = struct {
    version: []const u8,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const manifest = std.zon.parse.fromSlice(
        Manifest,
        b.allocator,
        @embedFile("build.zig.zon"),
        null,
        .{ .ignore_unknown_fields = true },
    ) catch @panic("failed to parse build.zig.zon version");

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", manifest.version);

    const kiln_dep = b.dependency("kiln", .{
        .target = target,
        .optimize = optimize,
    });
    const kiln_mod = kiln_dep.module("kiln");
    const kiln_baker = kiln_dep.artifact("kiln-bake-atlas");

    // Bake Dolly's Studio UI KLA1 font atlas at build time from Kiln's bundled OFL fonts
    const studio_atlas = kiln_build.addBakeAtlasStep(b, kiln_baker, .{
        .output_name = "dolly_studio_atlas.bin",
        .width = 2048,
        .max_height = 2048,
        .fonts = &.{
            .{ .path = kiln_dep.path("assets/fonts/PlusJakartaSans-Regular.ttf"), .sizes = "11,12,13,14,16,18" },
            .{ .path = kiln_dep.path("assets/fonts/PlusJakartaSans-Bold.ttf"), .sizes = "12,13,14,16,20" },
            .{ .path = kiln_dep.path("assets/fonts/JetBrainsMono-Medium.ttf"), .sizes = "11,12,13,14,16" },
        },
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_mod.addImport("kiln", kiln_mod);
    exe_mod.addOptions("build_options", build_options);
    exe_mod.addAnonymousImport("studio_atlas", .{ .root_source_file = studio_atlas });

    const exe = b.addExecutable(.{
        .name = "dolly",
        .root_module = exe_mod,
    });
    kiln_build.linkDesktop(exe, target);
    linkPng(exe);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run dolly CLI");
    run_step.dependOn(&run_cmd.step);

    // Unit, audio, and headless EGL/Studio/ffmpeg integration tests (no SDL3 window
    // required). GPU/ffmpeg tests skip when unavailable; DOLLY_TEST_STRICT=1 makes
    // them fail instead (CI sets it). `-Dtest-filter=<substring>` runs a subset.
    const test_filters = b.option([]const []const u8, "test-filter", "Only run tests whose names contain this substring") orelse &.{};
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addImport("kiln", kiln_mod);
    test_mod.addOptions("build_options", build_options);
    test_mod.addAnonymousImport("studio_atlas", .{ .root_source_file = studio_atlas });

    const unit_tests = b.addTest(.{
        .root_module = test_mod,
        .filters = test_filters,
    });
    kiln_build.linkHeadless(unit_tests, target);
    linkPng(unit_tests);
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit and headless EGL/Studio tests");
    test_step.dependOn(&run_unit_tests.step);
}

fn linkPng(step: *std.Build.Step.Compile) void {
    step.linkSystemLibrary("png16");
    step.linkSystemLibrary("z");
}
