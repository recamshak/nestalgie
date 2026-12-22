const std = @import("std");

/// `main/CMakeLists.txt` runs this build with the Espressif-fork Zig and passes every path option.
pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const rom = b.option(std.Build.LazyPath, "rom", "iNES ROM embedded in the firmware") orelse
        return missingOption("rom");
    const cimport_include = b.option(std.Build.LazyPath, "cimport-include", "Directory holding zig_cimport_bundle.h") orelse
        return missingOption("cimport-include");

    const nestalgie = b.dependency("nestalgie", .{ .target = target });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        // Symbols keep the IDF panic backtraces readable.
        .strip = false,
        .imports = &.{
            .{ .name = "nestalgie", .module = nestalgie.module("nestalgie") },
        },
    });
    mod.addIncludePath(cimport_include);
    mod.addAnonymousImport("rom", .{ .root_source_file = rom });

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

fn missingOption(comptime name: []const u8) error{MissingBuildOption} {
    std.log.err("-D" ++ name ++ " is required. Build through `idf.py`, see README.md.", .{});
    return error.MissingBuildOption;
}
