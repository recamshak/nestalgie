//! Minimal frontend that proves the core builds without an operating system.
const std = @import("std");
const nestalgie = @import("nestalgie");

pub const std_options: std.Options = .{ .logFn = discardLog };

fn discardLog(
    comptime _: std.log.Level,
    comptime _: @EnumLiteral(),
    comptime _: []const u8,
    _: anytype,
) void {}

const Frontend = struct {
    palette: [64]u8 = std.simd.iota(u8, 64),
    controller1: nestalgie.Controller.Status = .{},
    audio_buffer: [512]i16 = undefined,
    last_scanline: [256]u8 = @splat(0),

    pub fn draw(self: *Frontend, _: u8, scanline: [256]u8) void {
        self.last_scanline = scanline;
    }

    pub fn swapAudioBuffer(self: *Frontend, _: []i16) []i16 {
        return &self.audio_buffer;
    }

    pub fn fetchController1(self: *Frontend) nestalgie.Controller.Status {
        return self.controller1;
    }
};

var frontend: Frontend = .{};
var cartridge_memory: nestalgie.Cartridge.Memory = .{};
var nes: nestalgie.Nes.Nes(Frontend) = undefined;

export fn nestalgie_load(rom: [*]const u8, rom_len: usize, sample_rate: u32) bool {
    const cartridge = nestalgie.Cartridge.load(rom[0..rom_len], &cartridge_memory) catch return false;
    nes.init(&frontend, cartridge, .{ .sample_rate = sample_rate, .buffer = &frontend.audio_buffer });
    return true;
}

export fn nestalgie_run_frame(controller1: u8) void {
    frontend.controller1 = @bitCast(controller1);
    nes.run_one_frame();
}
