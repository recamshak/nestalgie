const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("nestalgie", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });

    const exe = b.addExecutable(.{
        .name = "nestalgie",
        // Zig's self-hosted ELF linker rejects the R_X86_64_PC64 relocations in
        // the .sframe section of the system glibc crt1.o.
        .use_llvm = true,
        .use_lld = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/frontend/sdl/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "nestalgie", .module = mod },
            },
        }),
    });
    exe.root_module.linkSystemLibrary("SDL3", .{});
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const checksum_exe = b.addExecutable(.{
        .name = "nestalgie-checksum",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/frontend/checksum/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "nestalgie", .module = mod },
            },
        }),
    });
    const checksum_step = b.step("checksum", "Print a checksum of the pixels and audio of a ROM");
    const checksum_cmd = b.addRunArtifact(checksum_exe);
    checksum_step.dependOn(&checksum_cmd.step);
    if (b.args) |args| {
        checksum_cmd.addArgs(args);
    }

    // Xtensa (ESP32-S3) is not an upstream LLVM target. A 32-bit RISC-V target
    // stands in for it so that 32-bit `usize` and missing 64-bit atomics are
    // caught at compile time.
    const freestanding_target = b.resolveTargetQuery(.{ .cpu_arch = .riscv32, .os_tag = .freestanding });
    const freestanding_core = b.addObject(.{
        .name = "nestalgie-freestanding",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/frontend/freestanding/root.zig"),
            .target = freestanding_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "nestalgie", .module = b.createModule(.{
                    .root_source_file = b.path("src/root.zig"),
                    .target = freestanding_target,
                }) },
            },
        }),
    });
    const freestanding_step = b.step("freestanding", "Compile the core for a freestanding target");
    // Requesting the object file forces code generation, not only semantic analysis.
    _ = freestanding_core.getEmittedBin();
    freestanding_step.dependOn(&freestanding_core.step);

    const mod_tests = b.addTest(.{ .root_module = mod });
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
        .use_llvm = true,
        .use_lld = true,
    });
    const checksum_tests = b.addTest(.{ .root_module = checksum_exe.root_module });
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(mod_tests).step);
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);
    test_step.dependOn(&b.addRunArtifact(checksum_tests).step);
    test_step.dependOn(freestanding_step);

    const cpu_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cpu_test_suite.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const test_cpu_step = b.step("test-cpu", "Run the 65x02 CPU test suite");
    test_cpu_step.dependOn(&b.addRunArtifact(cpu_tests).step);
}
