//! Headless frontend and in-memory test cartridges for core tests.
const std = @import("std");
const AudioOutput = @import("./audio_output.zig").AudioOutput;
const Cartridge = @import("./cartridge.zig").Cartridge;
const Controller = @import("./controller.zig");
const LoopControl = @import("./frontend.zig").LoopControl;
const Nes = @import("./nes.zig").Nes;

const max_audio_buffer_len = 2048;

/// Hands two alternating audio buffers to the core and keeps statistics of the samples handed over.
pub const HeadlessFrontend = struct {
    palette: [64]u8 = std.simd.iota(u8, 64),
    controller1: Controller.Status = .{},
    audio_storage: [2][max_audio_buffer_len]i16 = undefined,
    audio_buffer_len: usize,
    filling_buffer_index: u1 = 0,
    handed_over_samples: SampleStats = .{},
    /// Frames `Nes.run` runs, drawn or skipped, before `pollInput` stops it.
    frames_before_stop: usize = 0,
    /// Makes `drawNextFrame` skip every other frame, starting with the second.
    skip_every_other_frame: bool = false,
    input_polls: usize = 0,
    controller_reads: usize = 0,
    draw_decisions: usize = 0,
    presented_frames: usize = 0,
    drawn_scanlines: usize = 0,
    drawn_pixels: std.hash.Crc32 = .init(),
    scanline: [256]u8 = undefined,

    pub const SampleStats = struct {
        count: usize = 0,
        sum: i64 = 0,
        min: i16 = std.math.maxInt(i16),
        max: i16 = std.math.minInt(i16),
        checksum: std.hash.Crc32 = .init(),

        fn add(self: *SampleStats, samples: []const i16) void {
            self.count += samples.len;
            self.checksum.update(std.mem.sliceAsBytes(samples));
            for (samples) |sample| {
                self.sum += sample;
                self.min = @min(self.min, sample);
                self.max = @max(self.max, sample);
            }
        }
    };

    pub fn beginScanline(self: *HeadlessFrontend, _: u8) *[256]u8 {
        self.drawn_scanlines += 1;
        return &self.scanline;
    }

    pub fn endScanline(self: *HeadlessFrontend, _: u8) void {
        self.drawn_pixels.update(&self.scanline);
    }

    fn fillingAudioBuffer(self: *HeadlessFrontend) []i16 {
        return self.audio_storage[self.filling_buffer_index][0..self.audio_buffer_len];
    }

    pub fn swapAudioBuffer(self: *HeadlessFrontend, filled: []i16) []i16 {
        std.debug.assert(filled.ptr == self.fillingAudioBuffer().ptr and filled.len == self.audio_buffer_len);
        self.handed_over_samples.add(filled);
        self.filling_buffer_index +%= 1;
        return self.fillingAudioBuffer();
    }

    pub fn fetchController1(self: *HeadlessFrontend) ?Controller.Status {
        self.controller_reads += 1;
        return self.controller1;
    }

    pub fn pollInput(self: *HeadlessFrontend) LoopControl {
        self.input_polls += 1;
        return if (self.input_polls <= self.frames_before_stop) .keep_running else .stop;
    }

    pub fn drawNextFrame(self: *HeadlessFrontend) bool {
        defer self.draw_decisions += 1;
        return !(self.skip_every_other_frame and self.draw_decisions % 2 == 1);
    }

    pub fn presentFrame(self: *HeadlessFrontend) void {
        self.presented_frames += 1;
    }
};

const prg_bank_size: usize = 16 * 1024;
pub const program_address = 0xC100;

/// Builds an iNES image with CHR-RAM whose PRG banks start with their own index.
/// `program` runs from `program_address` in the last bank and must end in a loop.
pub fn buildRom(comptime mapper_id: u8, comptime prg_bank_count: u8, program: []const u8) [16 + prg_bank_count * prg_bank_size]u8 {
    var rom: [16 + prg_bank_count * prg_bank_size]u8 = @splat(0);
    rom[0..4].* = "NES\x1A".*;
    rom[4] = prg_bank_count;
    rom[6] = (mapper_id & 0x0F) << 4;
    rom[7] = mapper_id & 0xF0;
    const prg_rom = rom[16..];
    for (0..prg_bank_count) |bank| prg_rom[bank * prg_bank_size] = @intCast(bank);
    const last_bank = prg_rom[(prg_bank_count - 1) * prg_bank_size ..];
    @memcpy(last_bank[program_address & 0x3FFF ..][0..program.len], program);
    std.mem.writeInt(u16, last_bank[0x3FFC..0x3FFE], program_address, .little);
    return rom;
}

/// Plays a pulse tone and changes its pitch on every VBlank it sees in PPUSTATUS.
pub const vblank_paced_tone = [_]u8{
    0xA9, 0x18, 0x8D, 0x01, 0x20, // LDA #$18; STA $2001
    0xA9, 0x01, 0x8D, 0x15, 0x40, // LDA #$01; STA $4015
    0xA9, 0xBF, 0x8D, 0x00, 0x40, // LDA #$BF; STA $4000
    0xA9, 0xFD, 0x8D, 0x02, 0x40, // LDA #$FD; STA $4002
    0xA9, 0x08, 0x8D, 0x03, 0x40, // LDA #$08; STA $4003
    0x2C, 0x02, 0x20, // $C119: BIT $2002
    0x10, 0xFB, // BPL $C119
    0xE6, 0x00, // INC $00
    0xA5, 0x00, 0x8D, 0x02, 0x40, // LDA $00; STA $4002
    0x4C, 0x19, 0xC1, // JMP $C119
};

/// `rom` is an image from `buildRom`.
pub fn prgBank(rom: []u8, index: usize) *[prg_bank_size]u8 {
    return rom[16 + index * prg_bank_size ..][0..prg_bank_size];
}

/// `rom` is an image from `buildRom`.
pub fn setNmiHandler(rom: []u8, address: u16) void {
    std.mem.writeInt(u16, rom[rom.len - 6 ..][0..2], address, .little);
}

/// `rom` is an image from `buildRom`.
pub fn setIrqHandler(rom: []u8, address: u16) void {
    std.mem.writeInt(u16, rom[rom.len - 2 ..][0..2], address, .little);
}

/// A `Nes` with a headless frontend. It initializes in place because `Nes` keeps pointers into it.
pub const HeadlessNes = struct {
    frontend: HeadlessFrontend,
    audio: AudioOutput(HeadlessFrontend) = undefined,
    cartridge_memory: Cartridge.Memory = .{},
    nes: Nes(HeadlessFrontend) = undefined,

    pub const AudioOptions = struct {
        sample_rate: u32 = 44_100,
        buffer_len: usize = 256,
    };

    pub fn init(self: *HeadlessNes, rom: []const u8) !void {
        try self.initWithAudio(rom, .{});
    }

    pub fn initWithAudio(self: *HeadlessNes, rom: []const u8, audio: AudioOptions) !void {
        std.debug.assert(audio.buffer_len <= max_audio_buffer_len);
        self.* = .{ .frontend = .{ .audio_buffer_len = audio.buffer_len } };
        self.audio = .init(&self.frontend, audio.sample_rate, self.frontend.fillingAudioBuffer());
        self.nes.init(&self.frontend, try Cartridge.load(rom, &self.cartridge_memory), &self.audio);
    }

    /// Samples handed over to the frontend plus those written into the buffer being filled.
    pub fn producedSampleCount(self: *const HeadlessNes) usize {
        return self.frontend.handed_over_samples.count + self.audio.pendingSamples().len;
    }

    pub fn expectSameAudio(expected: *const HeadlessNes, actual: *const HeadlessNes) !void {
        const expected_samples = &expected.frontend.handed_over_samples;
        const actual_samples = &actual.frontend.handed_over_samples;
        try std.testing.expectEqual(expected_samples.count, actual_samples.count);
        try std.testing.expectEqual(expected_samples.checksum.final(), actual_samples.checksum.final());
        try std.testing.expectEqualSlices(i16, expected.audio.pendingSamples(), actual.audio.pendingSamples());
    }
};
