const std = @import("std");

/// `main/CMakeLists.txt` runs the install step with the Espressif-fork Zig and passes the path option.
/// The `test` step runs the target-independent frontend logic on the host with upstream Zig, and `test-fat` the FAT volume and its files.
pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const nestalgie = b.dependency("nestalgie", .{ .target = target }).module("nestalgie");

    const test_step = b.step("test", "Run the host unit tests");
    for ([_][]const u8{ "src/PadLink.zig", "src/Settings.zig", "src/SkipPolicy.zig", "src/Volume.zig", "src/band_buffers.zig", "src/brightness.zig", "src/levels.zig", "src/pad_model.zig", "src/partition_table.zig", "src/rgb565.zig" }) |path| {
        const unit_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "nestalgie", .module = nestalgie }},
        }) });
        test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    }

    const fat_test_step = b.step("test-fat", "Run the host tests of the FAT volume and its files against the FatFs of ESP-IDF in IDF_PATH");
    fat_test_step.dependOn(fatTests(b, target, optimize, nestalgie));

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

fn fatTests(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, nestalgie: *std.Build.Module) *std.Build.Step {
    // The cached build configuration does not depend on the environment, so a later change of IDF_PATH would have no effect.
    b.graph.poisonCache();
    const idf_path = b.graph.environ_map.get("IDF_PATH") orelse
        return &b.addFail("The `test-fat` step compiles the FatFs of ESP-IDF. Set IDF_PATH to the ESP-IDF directory, see README.md.").step;
    const components: std.Build.LazyPath = .{ .cwd_relative = b.pathJoin(&.{ idf_path, "components" }) };
    const fatfs = components.path(b, "fatfs");

    // `ffconf.h` includes the FreeRTOS headers for its mutexes, which `port/linux/ffsystem.c` does without.
    const empty_headers = b.addWriteFiles();
    _ = empty_headers.add("freertos/FreeRTOS.h", "");
    _ = empty_headers.add("freertos/semphr.h", "");
    const include_paths = [_]std.Build.LazyPath{
        b.path("host_test"),
        b.path("main"),
        empty_headers.getDirectory(),
        fatfs.path(b, "src"),
        fatfs.path(b, "diskio"),
        components.path(b, "esp_common/include"),
    };

    const idf_c = b.addTranslateC(.{
        .root_source_file = b.path("host_test/idf.h"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.createModule(.{
        .root_source_file = b.path("src/fat_files.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "nestalgie", .module = nestalgie }},
    });
    tests.addCSourceFiles(.{
        .root = fatfs,
        .files = &.{ "src/ff.c", "src/ffunicode.c", "port/linux/ffsystem.c", "diskio/diskio.c" },
        // The C standard of the IDF build.
        .flags = &.{"-std=gnu23"},
    });
    for (include_paths) |path| {
        idf_c.addIncludePath(path);
        tests.addIncludePath(path);
    }
    tests.addImport("idf_c", idf_c.createModule());
    return &b.addRunArtifact(b.addTest(.{ .root_module = tests })).step;
}
