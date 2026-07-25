const std = @import("std");
const INes = @import("../ines.zig").INes;

pub const NROM = struct {
    prg_rom: []u8,
    chr_rom: []u8,
    address_mask: u16,
    vram: []u8,

    pub inline fn read_u8(self: *NROM, address: u16) u8 {
        return self.prg_rom[address & self.address_mask];
    }

    pub inline fn write_u8(self: *NROM, address: u16, value: u8) void {
        self.prg_rom[address & self.address_mask] = value;
    }

    pub inline fn ppu_ptr(self: *NROM, address: u16) [*]u8 {
        return switch (address & 0x2000) {
            0x0000 => self.chr_rom[address & 0x1FFF ..].ptr,
            0x2000 => self.vram[address & 0x07FF ..].ptr,
            else => unreachable,
        };
    }

    pub inline fn ppu_write(self: *NROM, address: u16, value: u8) void {
        self.ppu_ptr(address)[0] = value;
    }

    pub fn getPointer(self: *NROM, address: u16) [*]u8 {
        return self.prg_rom[address & self.address_mask ..].ptr;
    }

    pub fn from_ines(allocator: std.mem.Allocator, ines: *const INes) !NROM {
        const chr_rom = if (ines.chr_rom.len == 0) try allocator.alloc(u8, 8 * 1024) else ines.chr_rom;
        const vram = try allocator.alloc(u8, 2048);
        return .{
            .prg_rom = ines.prg_rom,
            .chr_rom = chr_rom,
            .address_mask = if (ines.header.prg_rom_size == 1) 0x3FFF else 0x7FFF,
            .vram = vram,
        };
    }
};
