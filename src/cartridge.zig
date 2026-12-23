const std = @import("std");
const NROM = @import("mapper/nrom.zig").NROM;
const MMC1 = @import("mapper/mmc1.zig").MMC1;
const UXROM = @import("mapper/uxrom.zig").UXROM;
const ppu_memory = @import("mapper/ppu_memory.zig");
const INes = @import("ines.zig");

pub const CartridgeError = error{UnsupportedMapper} || INes.ParseError;

pub const Cartridge = union(enum) {
    nrom: NROM,
    mmc1: MMC1,
    uxrom: UXROM,

    /// RAM used by the cartridge. It must outlive the `Cartridge`.
    pub const Memory = struct {
        chr_ram: [ppu_memory.chr_size]u8 = @splat(0),
        vram: [ppu_memory.vram_size]u8 = @splat(0),
    };

    pub fn read_u8(self: *Cartridge, address: u16) u8 {
        return switch (self.*) {
            inline else => |*m| m.read_u8(address),
        };
    }

    pub fn write_u8(self: *Cartridge, address: u16, value: u8) void {
        switch (self.*) {
            inline else => |*m| m.write_u8(address, value),
        }
    }

    /// Pattern tables and nametables as currently mapped. A mapper write can change the mapping.
    pub fn ppuMemory(self: *const Cartridge) *const ppu_memory.PpuMemory {
        return switch (self.*) {
            inline else => |*m| m.ppuMemory(),
        };
    }

    pub fn ppu_read(self: *Cartridge, address: u16) u8 {
        return switch (self.*) {
            inline else => |*m| m.ppu_read(address),
        };
    }

    pub fn ppu_write(self: *Cartridge, address: u16, value: u8) void {
        switch (self.*) {
            inline else => |*m| m.ppu_write(address, value),
        }
    }

    pub fn getPointer(self: *Cartridge, address: u16) [*]const u8 {
        return switch (self.*) {
            inline else => |*m| m.getPointer(address),
        };
    }

    /// `rom` is an iNES image. It must outlive the `Cartridge`.
    pub fn load(rom: []const u8, memory: *Memory) CartridgeError!Cartridge {
        const ines = try INes.parse(rom);
        const ppu = ppu_memory.PpuMemory.init(ines.chr_rom, &memory.chr_ram, &memory.vram);
        return switch (ines.mapper_id()) {
            0 => .{ .nrom = NROM.from_ines(&ines, ppu) },
            2 => .{ .uxrom = UXROM.from_ines(&ines, ppu) },
            else => {
                std.log.err("Unsupported mapper with ID: {d}", .{ines.mapper_id()});
                return CartridgeError.UnsupportedMapper;
            },
        };
    }
};
