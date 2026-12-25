//! Draws the picture on the ST7789 LCD, plays the audio on the MAX98357A, applies and saves the touch
//! controls, reads the pad and the SD card, and logs the emulation speed.
//! Audio pacing sets the emulation speed.
const std = @import("std");
const nestalgie = @import("nestalgie");
const idf = @import("idf.zig");
const Audio = @import("Audio.zig");
const Backlight = @import("Backlight.zig");
const Lcd = @import("Lcd.zig");
const Levels = @import("levels.zig").Levels;
const Pad = @import("Pad.zig");
const Profiler = @import("Profiler.zig");
const SavePolicy = @import("SavePolicy.zig");
const SdCard = @import("SdCard.zig");
const SkipPolicy = @import("SkipPolicy.zig");
const Touch = @import("Touch.zig");
const TouchControls = @import("TouchControls.zig");
const level_store = @import("level_store.zig");
const rgb565 = @import("rgb565.zig");

const Self = @This();

pub const visible_scanline_range = Lcd.visible_scanline_range;

const fps_log_interval_us = std.time.us_per_s;
const brightness_sensitivity = @as(f32, idf.c.CONFIG_NESTALGIE_TOUCH_BRIGHTNESS_SENSITIVITY_PERCENT) / 100;
const volume_sensitivity = @as(f32, idf.c.CONFIG_NESTALGIE_TOUCH_VOLUME_SENSITIVITY_PERCENT) / 100;

palette: [64]u16 = rgb565.palette,
lcd: Lcd,
audio: Audio,
touch: Touch,
controls: TouchControls,
save_policy: SavePolicy,
skip_policy: SkipPolicy = .{},
/// Null while no pad is connected.
controller1: ?nestalgie.Controller.Status = null,
frames_since_log: u32 = 0,
drawn_frames_since_log: u32 = 0,
/// Set by `start`.
last_log_us: i64 = undefined,

/// The backlight already has the brightness of `levels`.
pub fn init(levels: Levels) idf.Error!Self {
    return .{
        .lcd = try .init(),
        .audio = try .init(.init(levels.volume_percent)),
        .touch = try .init(),
        .controls = .{
            .brightness = .init(levels.brightness_percent),
            .volume = .init(levels.volume_percent),
            .brightness_sensitivity = brightness_sensitivity,
            .volume_sensitivity = volume_sensitivity,
        },
        .save_policy = .init(levels),
    };
}

/// Starts the audio and the speed measurement. Reading the SD card between this and the main loop would count as audio
/// underruns and make the first frames skip.
pub fn start(self: *Self) idf.Error!void {
    try self.audio.start();
    self.last_log_us = idf.c.esp_timer_get_time();
}

pub fn beginScanline(self: *Self, y: u8) *[256]u16 {
    return self.lcd.beginScanline(y);
}

pub fn endScanline(self: *Self, y: u8) void {
    self.lcd.endScanline(y);
}

/// `Audio.play` copies the samples into DMA memory, so the core refills the same buffer.
pub fn swapAudioBuffer(self: *Self, filled: []i16) []i16 {
    self.audio.play(filled[0..Audio.buffer_samples]);
    return filled;
}

pub fn fetchController1(self: *Self) ?nestalgie.Controller.Status {
    return self.controller1;
}

pub fn pollInput(self: *Self) nestalgie.LoopControl {
    const now_us = idf.c.esp_timer_get_time();
    const elapsed_us = now_us - self.last_log_us;
    if (elapsed_us >= fps_log_interval_us) {
        std.log.info("{d:.1} FPS emulated, {d:.1} FPS drawn, {d} frames skipped, {d} audio underruns", .{
            framesPerSecond(self.frames_since_log, elapsed_us),
            framesPerSecond(self.drawn_frames_since_log, elapsed_us),
            self.frames_since_log - self.drawn_frames_since_log,
            self.audio.takeUnderruns(),
        });
        self.frames_since_log = 0;
        self.drawn_frames_since_log = 0;
        self.last_log_us = now_us;
    }
    self.frames_since_log += 1;
    if (Profiler.enabled) Profiler.printFullBatch();
    self.applyTouch() catch |err| std.debug.panic("cannot apply the touch input: {t}", .{err});
    self.saveSettledLevels(now_us);
    self.controller1 = Pad.poll();
    return .keep_running;
}

/// Runs between two frames, so the touch transfer follows the last LCD band on the bus.
fn applyTouch(self: *Self) idf.Error!void {
    const adjusted_setting = self.controls.update(try self.touch.poll()) orelse return;
    switch (adjusted_setting) {
        .brightness => try Backlight.setBrightness(self.controls.brightness.percent()),
        .volume => self.audio.volume.set(self.controls.volume.percent()),
    }
}

fn saveSettledLevels(self: *Self, now_us: i64) void {
    const levels: Levels = .{
        .brightness_percent = self.controls.brightness.percent(),
        .volume_percent = self.controls.volume.percent(),
    };
    if (!self.save_policy.update(levels, now_us)) return;
    level_store.save(levels) catch |err| {
        std.log.err("cannot save the brightness and the volume: {t}", .{err});
        return;
    };
    self.save_policy.stored = levels;
    std.log.info("saved brightness {d}% and volume {d}%", .{ levels.brightness_percent, levels.volume_percent });
}

pub fn drawNextFrame(self: *Self) bool {
    return self.skip_policy.drawNextFrame(self.audio.queue());
}

pub fn presentFrame(self: *Self) void {
    self.drawn_frames_since_log += 1;
}

pub fn listFolder(_: *Self, path: []const u8, listing: *nestalgie.FolderListing) anyerror!void {
    return SdCard.listFolder(path, listing);
}

pub fn readFile(_: *Self, path: []const u8, allocator: std.mem.Allocator) anyerror![]u8 {
    return SdCard.readFile(path, allocator);
}

fn framesPerSecond(frames: u32, elapsed_us: i64) f32 {
    return @as(f32, @floatFromInt(frames)) * std.time.us_per_s / @as(f32, @floatFromInt(elapsed_us));
}
