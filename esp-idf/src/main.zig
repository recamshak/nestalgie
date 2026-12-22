const std = @import("std");
const nestalgie = @import("nestalgie");
const idf = @import("idf.zig");
const Frontend = @import("Frontend.zig");

pub const std_options: std.Options = .{ .logFn = idf.log, .log_level = idf.log_level };
pub const panic = std.debug.FullPanic(idf.abort);

/// `build.zig` maps the `-Drom` file to this import.
const rom = @embedFile("rom");

var frontend: Frontend = undefined;
var cartridge_memory: nestalgie.Cartridge.Memory = .{};
var nes: nestalgie.Nes.Nes(Frontend) = undefined;

comptime {
    // Nothing calls `idf.check` yet. Referencing it keeps its body compiled.
    _ = &idf.check;
}

export fn app_main() void {
    frontend = .init();
    const cartridge = nestalgie.Cartridge.load(rom, &cartridge_memory) catch |err|
        std.debug.panic("cannot load the ROM: {t}", .{err});
    nes.init(&frontend, cartridge, .{ .sample_rate = Frontend.sample_rate, .buffer = &frontend.audio_buffer });
    std.log.info("running a {d} byte ROM headless", .{rom.len});
    nes.run();
}
