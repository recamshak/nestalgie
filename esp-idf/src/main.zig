const std = @import("std");
const nestalgie = @import("nestalgie");
const idf = @import("idf.zig");
const Backlight = @import("Backlight.zig");
const Benchmark = @import("Benchmark.zig");
const Frontend = @import("Frontend.zig");
const Lcd = @import("Lcd.zig");
const Levels = @import("levels.zig").Levels;
const Profiler = @import("Profiler.zig");
const SdCard = @import("SdCard.zig");
const level_store = @import("level_store.zig");
const spi_bus = @import("spi_bus.zig");

pub const std_options: std.Options = .{ .logFn = idf.log, .log_level = idf.log_level };
pub const panic = std.debug.FullPanic(idf.abort);

var frontend: Frontend = undefined;
var cartridge_memory: nestalgie.Cartridge.Memory = .{};
var nes: nestalgie.Nes.Nes(Frontend) = undefined;

const sd_card_retry_ticks = idf.c.CONFIG_FREERTOS_HZ;

export fn app_main() void {
    const levels: Levels = level_store.load() catch |err| defaults: {
        std.log.err("cannot load the saved brightness and volume: {t}", .{err});
        break :defaults .{};
    };
    std.log.info("starting at brightness {d}% and volume {d}%", .{ levels.brightness_percent, levels.volume_percent });
    Backlight.init(levels.brightness_percent) catch |err| std.debug.panic("cannot start the backlight: {t}", .{err});
    spi_bus.init(Lcd.max_transfer_bytes) catch |err| std.debug.panic("cannot start the SPI bus: {t}", .{err});
    const rom = waitForRom();
    if (Benchmark.enabled) Benchmark.run(rom);
    frontend = Frontend.init(levels) catch |err| std.debug.panic("cannot start the frontend: {t}", .{err});
    const cartridge = nestalgie.Cartridge.load(rom, &cartridge_memory) catch |err|
        std.debug.panic("cannot load the ROM: {t}", .{err});
    nes.init(&frontend, cartridge, .{ .sample_rate = frontend.audio.sample_rate, .buffer = &frontend.audio.buffer });
    std.log.info("running a {d} byte ROM", .{rom.len});
    if (Profiler.enabled) Profiler.start() catch |err| std.debug.panic("cannot start the profiler: {t}", .{err});
    nes.run();
}

/// Retries instead of panicking, because a restart turns the backlight off.
fn waitForRom() []const u8 {
    while (true) {
        if (readRomFromSdCard()) |rom| return rom else |err| {
            std.log.err("cannot read a ROM from the SD card: {t}", .{err});
            idf.c.vTaskDelay(sd_card_retry_ticks);
        }
    }
}

/// Unmounting leaves the SPI bus to the LCD and the touch controller and frees the internal RAM of the file system.
fn readRomFromSdCard() ![]const u8 {
    const sd_card: SdCard = try .mount();
    // A failed read must unmount too, or the next attempt could not mount the card.
    const rom = sd_card.readFirstFile();
    try sd_card.unmount();
    return rom;
}
