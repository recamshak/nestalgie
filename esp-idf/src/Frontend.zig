//! Draws the picture on the ST7789 LCD, discards the audio and logs the emulation speed.
const std = @import("std");
const nestalgie = @import("nestalgie");
const idf = @import("idf.zig");
const Lcd = @import("Lcd.zig");
const rgb565 = @import("rgb565.zig");

const Self = @This();

pub const sample_rate = 44_100;
const fps_log_interval_us = std.time.us_per_s;

palette: [64]u16 = rgb565.palette,
lcd: Lcd,
bands: Lcd.Bands,
audio_buffer: [512]i16 = undefined,
frames_since_log: u32 = 0,
skipped_frames_since_log: u32 = 0,
last_log_us: i64,

pub fn init() idf.Error!Self {
    const lcd, const bands = try Lcd.init();
    return .{ .lcd = lcd, .bands = bands, .last_log_us = idf.c.esp_timer_get_time() };
}

pub fn beginScanline(self: *Self, y: u8) *[256]u16 {
    if (Lcd.Bands.startsBand(y)) Lcd.waitForFreeBandBuffer();
    return self.bands.scanline(y);
}

pub fn endScanline(self: *Self, y: u8) void {
    if (self.bands.endScanline(y)) |band| self.lcd.drawBand(band);
}

pub fn swapAudioBuffer(self: *Self, _: []i16) []i16 {
    return &self.audio_buffer;
}

pub fn fetchController1(_: *Self) nestalgie.Controller.Status {
    return .{};
}

pub fn pollInput(self: *Self) nestalgie.LoopControl {
    const now_us = idf.c.esp_timer_get_time();
    const elapsed_us = now_us - self.last_log_us;
    if (elapsed_us >= fps_log_interval_us) {
        const fps = @as(f32, @floatFromInt(self.frames_since_log)) * std.time.us_per_s / @as(f32, @floatFromInt(elapsed_us));
        std.log.info("{d:.1} FPS, {d} of {d} frames skipped", .{ fps, self.skipped_frames_since_log, self.frames_since_log });
        self.frames_since_log = 0;
        self.skipped_frames_since_log = 0;
        self.last_log_us = now_us;
    }
    self.frames_since_log += 1;
    return .keep_running;
}

/// Skips the frame while the last band of the previous one is still in flight.
pub fn drawNextFrame(self: *Self) bool {
    if (!Lcd.isBusy()) return true;
    self.skipped_frames_since_log += 1;
    return false;
}

pub fn presentFrame(_: *Self) void {}
