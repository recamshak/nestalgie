const std = @import("std");
const nestalgie = @import("nestalgie");
const idf = @import("idf.zig");
const Benchmark = @import("Benchmark.zig");
const Frontend = @import("Frontend.zig");
const Profiler = @import("Profiler.zig");

pub const std_options: std.Options = .{ .logFn = idf.log, .log_level = idf.log_level };
pub const panic = std.debug.FullPanic(idf.abort);

/// `build.zig` maps the `-Drom` file to this import.
const rom = @embedFile("rom");

var frontend: Frontend = undefined;
var cartridge_memory: nestalgie.Cartridge.Memory = .{};
var nes: nestalgie.Nes.Nes(Frontend) = undefined;

export fn app_main() void {
    if (Benchmark.enabled) Benchmark.run(rom);
    frontend = Frontend.init() catch |err| std.debug.panic("cannot start the frontend: {t}", .{err});
    const cartridge = nestalgie.Cartridge.load(rom, &cartridge_memory) catch |err|
        std.debug.panic("cannot load the ROM: {t}", .{err});
    nes.init(&frontend, cartridge, .{ .sample_rate = frontend.audio.sample_rate, .buffer = &frontend.audio.buffer });
    std.log.info("running a {d} byte ROM", .{rom.len});
    if (Profiler.enabled) Profiler.start() catch |err| std.debug.panic("cannot start the profiler: {t}", .{err});
    nes.run();
}
