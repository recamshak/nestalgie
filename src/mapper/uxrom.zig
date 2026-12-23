const std = @import("std");
const INes = @import("../ines.zig").INes;
const PpuMemory = @import("ppu_memory.zig").PpuMemory;

const prg_bank_size = 16 * 1024;

pub const UXROM = struct {
    prg_rom: []const u8,
    prg_bank_count: u8,
    active_prg_bank: *const [prg_bank_size]u8,
    fixed_prg_bank: *const [prg_bank_size]u8,
    ppu_memory: PpuMemory,

    fn prgBank(self: *const UXROM, index: usize) *const [prg_bank_size]u8 {
        return self.prg_rom[index * prg_bank_size ..][0..prg_bank_size];
    }

    pub inline fn read_u8(self: *UXROM, address: u16) u8 {
        return if (address & 0x4000 == 0)
            self.active_prg_bank[address & 0x3FFF]
        else
            self.fixed_prg_bank[address & 0x3FFF];
    }

    pub inline fn write_u8(self: *UXROM, _: u16, value: u8) void {
        self.active_prg_bank = self.prgBank(value % self.prg_bank_count);
    }

    pub inline fn ppuMemory(self: *const UXROM) *const PpuMemory {
        return &self.ppu_memory;
    }

    pub inline fn ppu_read(self: *UXROM, address: u16) u8 {
        return self.ppu_memory.read(address);
    }

    pub inline fn ppu_write(self: *UXROM, address: u16, value: u8) void {
        self.ppu_memory.write(address, value);
    }

    pub fn getPointer(self: *UXROM, address: u16) [*]const u8 {
        return switch (address & 0xC000) {
            0x8000 => self.active_prg_bank[address & 0x3FFF ..].ptr,
            0xC000 => self.fixed_prg_bank[address & 0x3FFF ..].ptr,
            else => unreachable,
        };
    }

    pub fn from_ines(ines: *const INes, ppu_memory: PpuMemory) UXROM {
        std.log.info("Header: {any}", .{ines.header});
        var uxrom: UXROM = .{
            .prg_rom = ines.prg_rom,
            .prg_bank_count = ines.header.prg_rom_size,
            .active_prg_bank = undefined,
            .fixed_prg_bank = undefined,
            .ppu_memory = ppu_memory,
        };
        uxrom.active_prg_bank = uxrom.prgBank(0);
        uxrom.fixed_prg_bank = uxrom.prgBank(uxrom.prg_bank_count - 1);
        return uxrom;
    }
};
