//! Headless frontend that plays `smb_input_script` and hashes the output of the core in the order it arrives.
const std = @import("std");
const nestalgie = @import("nestalgie");

const Frontend = @This();

palette: [64]u16 = std.simd.iota(u16, 64),
scanline: [256]u16 = undefined,
audio_buffer: [256]i16 = undefined,
output_hash: std.hash.Fnv1a_64 = .init(),
frame: u32 = 0,
frame_count: u32,

pub fn beginScanline(self: *Frontend, _: u8) *[256]u16 {
    return &self.scanline;
}

pub fn endScanline(self: *Frontend, _: u8) void {
    self.output_hash.update(std.mem.asBytes(&self.scanline));
}

pub fn swapAudioBuffer(self: *Frontend, filled: []i16) []i16 {
    self.output_hash.update(std.mem.sliceAsBytes(filled));
    return filled;
}

pub fn fetchController1(self: *Frontend) ?nestalgie.Controller.Status {
    return nestalgie.smb_input_script.controller1(self.frame);
}

pub fn pollInput(self: *Frontend) nestalgie.LoopControl {
    return if (self.frame < self.frame_count) .keep_running else .stop;
}

pub fn drawNextFrame(_: *Frontend) bool {
    return true;
}

pub fn presentFrame(self: *Frontend) void {
    self.frame += 1;
}

pub fn checksum(self: *Frontend) u64 {
    return self.output_hash.final();
}

fn checksumOfScanline(pixels: [256]u16) u64 {
    var frontend: Frontend = .{ .frame_count = 1 };
    frontend.beginScanline(0).* = pixels;
    frontend.endScanline(0);
    return frontend.checksum();
}

fn checksumOfAudio(samples: [256]i16) u64 {
    var frontend: Frontend = .{ .frame_count = 1 };
    frontend.audio_buffer = samples;
    _ = frontend.swapAudioBuffer(&frontend.audio_buffer);
    return frontend.checksum();
}

test "a difference in any single pixel of a scanline changes the checksum" {
    const pixels: [256]u16 = @splat(0x0F);
    for (0..pixels.len) |x| {
        var changed = pixels;
        changed[x] = 0x10;
        try std.testing.expect(checksumOfScanline(pixels) != checksumOfScanline(changed));
    }
}

test "a difference in any single audio sample changes the checksum" {
    const samples: [256]i16 = @splat(1000);
    for (0..samples.len) |i| {
        var changed = samples;
        changed[i] += 1;
        try std.testing.expect(checksumOfAudio(samples) != checksumOfAudio(changed));
    }
}
