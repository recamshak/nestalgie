//! Headless frontend. It skips every frame, discards the audio and logs the emulation speed.
const std = @import("std");
const nestalgie = @import("nestalgie");
const idf = @import("idf.zig");

const Self = @This();

pub const sample_rate = 44_100;
const fps_log_interval_us = std.time.us_per_s;

palette: [64]u16 = @splat(0),
audio_buffer: [512]i16 = undefined,
frames_since_log: u32 = 0,
last_log_us: i64,

pub fn init() Self {
    return .{ .last_log_us = idf.c.esp_timer_get_time() };
}

pub fn beginScanline(_: *Self, _: u8) *[256]u16 {
    @panic("the headless frontend draws no frame");
}

pub fn endScanline(_: *Self, _: u8) void {}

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
        std.log.info("{d:.1} FPS", .{fps});
        self.frames_since_log = 0;
        self.last_log_us = now_us;
    }
    self.frames_since_log += 1;
    return .keep_running;
}

pub fn drawNextFrame(_: *Self) bool {
    return false;
}

pub fn presentFrame(_: *Self) void {}
