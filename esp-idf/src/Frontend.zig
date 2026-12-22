//! Draws the picture on the ST7789 LCD, plays the audio on the MAX98357A and logs the emulation speed.
//! Audio pacing sets the emulation speed.
const std = @import("std");
const nestalgie = @import("nestalgie");
const idf = @import("idf.zig");
const Audio = @import("Audio.zig");
const Lcd = @import("Lcd.zig");
const Profiler = @import("Profiler.zig");
const rgb565 = @import("rgb565.zig");

const Self = @This();

const fps_log_interval_us = std.time.us_per_s;

palette: [64]u16 = rgb565.palette,
lcd: Lcd,
audio: Audio,
frames_since_log: u32 = 0,
skipped_frames_since_log: u32 = 0,
last_log_us: i64,

pub fn init() idf.Error!Self {
    return .{ .lcd = try .init(), .audio = try .init(), .last_log_us = idf.c.esp_timer_get_time() };
}

pub fn beginScanline(self: *Self, y: u8) *[256]u16 {
    return self.lcd.beginScanline(y);
}

pub fn endScanline(self: *Self, y: u8) void {
    self.lcd.endScanline(y);
}

/// `Audio.play` copies the samples into DMA memory, so the core refills the same buffer.
pub fn swapAudioBuffer(self: *Self, filled: []i16) []i16 {
    self.audio.play(filled);
    return filled;
}

pub fn fetchController1(_: *Self) nestalgie.Controller.Status {
    return .{};
}

pub fn pollInput(self: *Self) nestalgie.LoopControl {
    const now_us = idf.c.esp_timer_get_time();
    const elapsed_us = now_us - self.last_log_us;
    if (elapsed_us >= fps_log_interval_us) {
        const fps = @as(f32, @floatFromInt(self.frames_since_log)) * std.time.us_per_s / @as(f32, @floatFromInt(elapsed_us));
        std.log.info("{d:.1} FPS, {d} of {d} frames skipped, {d} audio underruns", .{ fps, self.skipped_frames_since_log, self.frames_since_log, self.audio.takeUnderruns() });
        self.frames_since_log = 0;
        self.skipped_frames_since_log = 0;
        self.last_log_us = now_us;
    }
    self.frames_since_log += 1;
    if (Profiler.enabled) Profiler.printFullBatch();
    return .keep_running;
}

/// Skips the frame while the last band of the previous one is still in flight.
pub fn drawNextFrame(self: *Self) bool {
    if (!Lcd.isBusy()) return true;
    self.skipped_frames_since_log += 1;
    return false;
}

pub fn presentFrame(_: *Self) void {}
