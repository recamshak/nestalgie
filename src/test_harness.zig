//! Headless frontend and in-memory test cartridges for core tests.
const std = @import("std");
const Cartridge = @import("./cartridge.zig").Cartridge;
const Controller = @import("./controller.zig");
const Nes = @import("./nes.zig").Nes;

pub const HeadlessFrontend = struct {
    palette: [64]u8 = std.simd.iota(u8, 64),
    controller1: Controller.Status = .{},
    audio_sample_count: usize = 0,

    pub fn draw(_: *HeadlessFrontend, _: u8, _: [256]u8) void {}

    pub fn queueAudioSample(self: *HeadlessFrontend, _: u8) void {
        self.audio_sample_count += 1;
    }

    pub fn fetchController1(self: *HeadlessFrontend) Controller.Status {
        return self.controller1;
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

/// A `Nes` with a headless frontend. It initializes in place because `Nes` keeps pointers into it.
pub const HeadlessNes = struct {
    frontend: HeadlessFrontend = .{},
    cartridge_memory: Cartridge.Memory = .{},
    nes: Nes(HeadlessFrontend) = undefined,

    pub fn init(self: *HeadlessNes, rom: []const u8) !void {
        self.* = .{};
        self.nes.init(&self.frontend, try Cartridge.load(rom, &self.cartridge_memory));
    }
};
