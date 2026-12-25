const std = @import("std");

/// `main/CMakeLists.txt` runs the install step with the Espressif-fork Zig and passes the path option.
/// The `test` step runs the target-independent frontend logic on the host with upstream Zig.
pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const nestalgie = b.dependency("nestalgie", .{ .target = target }).module("nestalgie");

    const test_step = b.step("test", "Run the host unit tests");
    for ([_][]const u8{ "src/Level.zig", "src/PadLink.zig", "src/SavePolicy.zig", "src/SkipPolicy.zig", "src/Swipe.zig", "src/TouchControls.zig", "src/Volume.zig", "src/band_buffers.zig", "src/brightness.zig", "src/gpt.zig", "src/levels.zig", "src/pad_model.zig", "src/rgb565.zig" }) |path| {
        const unit_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "nestalgie", .module = nestalgie }},
        }) });
        test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    }

    const cimport_include = b.option(std.Build.LazyPath, "cimport-include", "Directory holding zig_cimport_bundle.h") orelse {
        b.getInstallStep().dependOn(&b.addFail("-Dcimport-include is required. Build through `idf.py`, see README.md.").step);
        return;
    };

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        // Symbols keep the IDF panic backtraces readable.
        .strip = false,
        .imports = &.{
            .{ .name = "nestalgie", .module = nestalgie },
        },
    });
    // `@cImport` is unsuitable here. When Zig reuses a cached `@cImport`, the library's cache manifest omits
    // the bundle, and later sdkconfig changes leave the library stale.
    const idf_c = b.addTranslateC(.{
        .root_source_file = cimport_include.path(b, "zig_cimport_bundle.h"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("idf_c", idf_c.createModule());

    const lib = b.addLibrary(.{
        .name = "nestalgie-esp",
        .linkage = .static,
        .root_module = mod,
    });
    // libgcc for Xtensa lacks 128-bit integer helpers such as `__udivti3`, which std uses.
    // compiler_rt exports weak symbols, so libgcc keeps precedence for everything else.
    lib.bundle_compiler_rt = true;
    b.installArtifact(lib);
}
