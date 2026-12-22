//! Minimal frontend that proves the core builds without an operating system.
//! The host supplies the `nestalgie_platform_*` functions. `nestalgie_platform_write_audio` blocks
//! until the audio device has room, because it paces `nestalgie_run`.
const std = @import("std");
const nestalgie = @import("nestalgie");

pub const std_options: std.Options = .{ .logFn = discardLog };

fn discardLog(
    comptime _: std.log.Level,
    comptime _: @EnumLiteral(),
    comptime _: []const u8,
    _: anytype,
) void {}

extern fn nestalgie_platform_poll_controller1() u8;
extern fn nestalgie_platform_write_audio(samples: [*]const i16, sample_count: usize) void;

const Frontend = struct {
    palette: [64]u8 = std.simd.iota(u8, 64),
    controller1: nestalgie.Controller.Status = .{},
    audio_buffer: [512]i16 = undefined,
    scanline: [256]u8 = @splat(0),

    pub fn beginScanline(self: *Frontend, _: u8) *[256]u8 {
        return &self.scanline;
    }

    pub fn endScanline(_: *Frontend, _: u8) void {}

    pub fn swapAudioBuffer(self: *Frontend, filled: []i16) []i16 {
        nestalgie_platform_write_audio(filled.ptr, filled.len);
        return &self.audio_buffer;
    }

    pub fn fetchController1(self: *Frontend) nestalgie.Controller.Status {
        return self.controller1;
    }

    pub fn pollInput(self: *Frontend) nestalgie.LoopControl {
        self.controller1 = @bitCast(nestalgie_platform_poll_controller1());
        return .keep_running;
    }

    pub fn drawNextFrame(_: *Frontend) bool {
        return true;
    }

    pub fn presentFrame(_: *Frontend) void {}
};

var frontend: Frontend = .{};
var cartridge_memory: nestalgie.Cartridge.Memory = .{};
var nes: nestalgie.Nes.Nes(Frontend) = undefined;

export fn nestalgie_load(rom: [*]const u8, rom_len: usize, sample_rate: u32) bool {
    const cartridge = nestalgie.Cartridge.load(rom[0..rom_len], &cartridge_memory) catch return false;
    nes.init(&frontend, cartridge, .{ .sample_rate = sample_rate, .buffer = &frontend.audio_buffer });
    return true;
}

export fn nestalgie_run() void {
    nes.run();
}
