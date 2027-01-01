const std = @import("std");
const kiln_build = @import("kiln");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const relocatable = b.option(bool, "relocatable", "Embed relocatable RPATH ($ORIGIN/../lib on Linux) for packaged release archives") orelse false;

    const manifest = @import("build.zig.zon");

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", manifest.version);

    const kiln_dep = b.dependency("kiln", .{
        .target = target,
        .optimize = optimize,
    });
    const kiln_mod = kiln_dep.module("kiln");
    const kiln_behaviors_mod = kiln_dep.module("kiln-behaviors");
    const kiln_agent_mod = kiln_dep.module("kiln-agent");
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
    exe_mod.addImport("kiln-behaviors", kiln_behaviors_mod);
    exe_mod.addImport("kiln-agent", kiln_agent_mod);
    exe_mod.addOptions("build_options", build_options);
    exe_mod.addAnonymousImport("studio_atlas", .{ .root_source_file = studio_atlas });
    if (relocatable and target.result.os.tag == .linux) {
        exe_mod.addRPathSpecial("$ORIGIN/../lib");
    }

    const exe = b.addExecutable(.{
        .name = "dolly",
        .root_module = exe_mod,
    });
    kiln_build.linkDesktop(exe, target);
    linkPng(b, exe, target, true);
    linkMacosObjc(exe, target);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run dolly CLI");
    run_step.dependOn(&run_cmd.step);

    // Unit, audio, and headless EGL/CGL/Studio/ffmpeg integration tests (no SDL3 window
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
    test_mod.addImport("kiln-behaviors", kiln_behaviors_mod);
    test_mod.addImport("kiln-agent", kiln_agent_mod);
    test_mod.addOptions("build_options", build_options);
    test_mod.addAnonymousImport("studio_atlas", .{ .root_source_file = studio_atlas });

    const unit_tests = b.addTest(.{
        .root_module = test_mod,
        .filters = test_filters,
    });
    kiln_build.linkHeadless(unit_tests, target);
    linkPng(b, unit_tests, target, false);
    linkMacosObjc(unit_tests, target);
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit and headless EGL/CGL/Studio tests");
    test_step.dependOn(&run_unit_tests.step);

    // Opt-in CPU-only tear stateful model host (kept out of default install and `zig build test`).
    const dolly_mod = b.createModule(.{
        .root_source_file = b.path("src/tear_root.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    dolly_mod.addImport("kiln", kiln_mod);
    dolly_mod.addImport("kiln-behaviors", kiln_behaviors_mod);
    dolly_mod.addImport("kiln-agent", kiln_agent_mod);
    dolly_mod.addOptions("build_options", build_options);
    dolly_mod.addAnonymousImport("studio_atlas", .{ .root_source_file = studio_atlas });

    const tear_host_mod = b.createModule(.{
        .root_source_file = b.path("test/tear/host.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    tear_host_mod.addImport("kiln", kiln_mod);
    tear_host_mod.addImport("dolly", dolly_mod);

    const tear_host = b.addExecutable(.{
        .name = "dolly-tear-host",
        .root_module = tear_host_mod,
    });
    kiln_build.linkHeadless(tear_host, b.graph.host);
    linkPng(b, tear_host, b.graph.host, false);
    linkMacosObjc(tear_host, b.graph.host);
    b.step("tear-host", "Install the CPU-only tear test host").dependOn(&b.addInstallArtifact(tear_host, .{}).step);
}

fn dirExists(io: std.Io, path: []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

fn addPrefixPaths(b: *std.Build, mod: *std.Build.Module, prefix: []const u8) void {
    const inc = b.pathJoin(&.{ prefix, "include" });
    if (dirExists(b.graph.io, inc)) mod.addSystemIncludePath(.{ .cwd_relative = inc });
    const lib = b.pathJoin(&.{ prefix, "lib" });
    if (dirExists(b.graph.io, lib)) mod.addLibraryPath(.{ .cwd_relative = lib });
}

fn addMacosSearchPaths(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    kiln_added_defaults: bool,
) void {
    if (target.result.os.tag != .macos or b.graph.host.result.os.tag != .macos) return;
    // macOS dyld aborts on duplicate LC_RPATH entries, so never add the same prefix twice
    // (kiln_build.linkDesktop already adds /opt/homebrew and /usr/local).
    const brew_raw = b.graph.environ_map.get("HOMEBREW_PREFIX") orelse "";
    const brew = std.mem.trimEnd(u8, brew_raw, "/");
    const is_default_prefix = std.mem.eql(u8, brew, "/opt/homebrew") or std.mem.eql(u8, brew, "/usr/local");
    if (brew.len > 0 and std.Io.Dir.path.isAbsolute(brew) and !is_default_prefix) {
        addPrefixPaths(b, mod, brew);
    }
    if (!kiln_added_defaults) {
        addPrefixPaths(b, mod, "/opt/homebrew");
        addPrefixPaths(b, mod, "/usr/local");
    }
}

/// `src/studio/macos_activity.zig` (App Nap opt-out) calls the Objective-C runtime and
/// `NSProcessInfo` directly. Frameworks add no LC_RPATH entries.
fn linkMacosObjc(step: *std.Build.Step.Compile, target: std.Build.ResolvedTarget) void {
    if (target.result.os.tag != .macos) return;
    step.root_module.linkFramework("Foundation", .{});
    step.root_module.linkSystemLibrary("objc", .{});
}

fn linkPng(
    b: *std.Build,
    step: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    kiln_added_defaults: bool,
) void {
    const m = step.root_module;
    addMacosSearchPaths(b, m, target, kiln_added_defaults);
    m.linkSystemLibrary("png16", .{});
    m.linkSystemLibrary("z", .{});
}
