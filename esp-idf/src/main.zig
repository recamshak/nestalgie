const std = @import("std");
const nestalgie = @import("nestalgie");
const idf = @import("idf.zig");
const Backlight = @import("Backlight.zig");
const Benchmark = @import("Benchmark.zig");
const Frontend = @import("Frontend.zig");
const Lcd = @import("Lcd.zig");
const Levels = @import("levels.zig").Levels;
const Pad = @import("Pad.zig");
const Profiler = @import("Profiler.zig");
const SdCard = @import("SdCard.zig");
const level_store = @import("level_store.zig");
const psram = @import("psram.zig");
const spi_bus = @import("spi_bus.zig");

pub const std_options: std.Options = .{ .logFn = idf.log, .log_level = idf.log_level };
pub const panic = std.debug.FullPanic(idf.abort);

var frontend: Frontend = undefined;
var main_loop: nestalgie.MainLoop(Frontend) = undefined;

const opens_menu_at_boot = @hasDecl(idf.c, "CONFIG_NESTALGIE_MENU_AT_BOOT");

/// Above the event task of esp_hid, which gets the initial priority of the main task and is not pinned to core 1.
const emulator_priority = 2;

const sd_card_retry_ticks = idf.c.CONFIG_FREERTOS_HZ;

export fn app_main() void {
    const levels: Levels = level_store.load() catch |err| defaults: {
        std.log.err("cannot load the saved brightness and volume: {t}", .{err});
        break :defaults .{};
    };
    std.log.info("starting at brightness {d}% and volume {d}%", .{ levels.brightness_percent, levels.volume_percent });
    Backlight.init(levels.brightness_percent) catch |err| std.debug.panic("cannot start the backlight: {t}", .{err});
    spi_bus.init(Lcd.max_transfer_bytes) catch |err| std.debug.panic("cannot start the SPI bus: {t}", .{err});
    if (Benchmark.enabled) Benchmark.run(waitForFirstRom());
    SdCard.enterSpiMode() catch |err| std.log.warn("cannot mount the SD card at startup: {t}", .{err});
    frontend = Frontend.init(levels) catch |err| std.debug.panic("cannot start the frontend: {t}", .{err});
    main_loop.init(&frontend, psram.allocator, .{ .path = SdCard.root_path, .name = "SD card" }, .{
        .sample_rate = frontend.audio.sample_rate,
        .buffer = &frontend.audio.buffer,
    });
    if (opens_menu_at_boot) main_loop.openMenu() else startFirstGame();
    if (Profiler.enabled) Profiler.start() catch |err| std.debug.panic("cannot start the profiler: {t}", .{err});
    Pad.start() catch |err| std.log.err("cannot start Bluetooth, playing without a pad: {t}", .{err});
    idf.c.vTaskPrioritySet(null, emulator_priority);
    std.log.info("{d} bytes of internal heap free, {d} in the largest block", .{
        idf.c.heap_caps_get_free_size(idf.c.MALLOC_CAP_INTERNAL),
        idf.c.heap_caps_get_largest_free_block(idf.c.MALLOC_CAP_INTERNAL),
    });
    frontend.start() catch |err| std.debug.panic("cannot start the audio: {t}", .{err});
    main_loop.run();
}

/// Retries instead of panicking, because a restart turns the backlight off.
fn startFirstGame() void {
    while (true) {
        return tryStartFirstGame() catch |err| {
            waitBeforeRetry(err);
            continue;
        };
    }
}

fn tryStartFirstGame() !void {
    const path = try SdCard.firstFile(psram.allocator);
    defer psram.allocator.free(path);
    try main_loop.startGame(path);
}

fn waitForFirstRom() []const u8 {
    while (true) {
        return readFirstRom() catch |err| {
            waitBeforeRetry(err);
            continue;
        };
    }
}

fn readFirstRom() ![]const u8 {
    const path = try SdCard.firstFile(psram.allocator);
    defer psram.allocator.free(path);
    return SdCard.readFile(path, psram.allocator);
}

fn waitBeforeRetry(err: anyerror) void {
    std.log.err("cannot start the first file of the SD card: {t}", .{err});
    idf.c.vTaskDelay(sd_card_retry_ticks);
}
