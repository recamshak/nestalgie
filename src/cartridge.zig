const std = @import("std");
const NROM = @import("mapper/nrom.zig").NROM;
const MMC1 = @import("mapper/mmc1.zig").MMC1;
const UXROM = @import("mapper/uxrom.zig").UXROM;
const MMC3 = @import("mapper/mmc3.zig").MMC3;
const PrgRam = @import("mapper/mmc3.zig").PrgRam;
const ppu_memory = @import("mapper/ppu_memory.zig");
const PrgWindows = @import("mapper/prg_memory.zig").PrgWindows;
const INes = @import("ines.zig");

pub const CartridgeError = error{UnsupportedMapper} || INes.ParseError;

pub const Cartridge = union(enum) {
    nrom: NROM,
    mmc1: MMC1,
    uxrom: UXROM,
    mmc3: MMC3,

    /// RAM used by the cartridge. It must outlive the `Cartridge`.
    pub const Memory = struct {
        chr_ram: [ppu_memory.chr_size]u8 = @splat(0),
        vram: [ppu_memory.vram_size]u8 = @splat(0),
        prg_ram: PrgRam = @splat(0),
    };

    /// A mapper write can change the mapping.
    pub fn prgWindows(self: *const Cartridge) PrgWindows {
        return switch (self.*) {
            inline else => |*m| m.prgWindows(),
        };
    }

    /// Writes a mapper register at $8000-$FFFF.
    pub fn write_u8(self: *Cartridge, address: u16, value: u8) void {
        switch (self.*) {
            inline else => |*m| m.write_u8(address, value),
        }
    }

    /// Writes to $6000-$7FFF.
    pub fn writePrgRam(self: *Cartridge, address: u16, value: u8) void {
        switch (self.*) {
            .mmc3 => |*mmc3| mmc3.writePrgRam(address, value),
            .nrom, .mmc1, .uxrom => {},
        }
    }

    /// The PPU calls this once per scanline that fetches patterns.
    pub fn clockScanlineCounter(self: *Cartridge) void {
        switch (self.*) {
            .mmc3 => |*mmc3| mmc3.scanline_counter.clock(),
            .nrom, .mmc1, .uxrom => {},
        }
    }

    pub fn irq(self: *const Cartridge) bool {
        return switch (self.*) {
            .mmc3 => |*mmc3| mmc3.scanline_counter.irq,
            .nrom, .mmc1, .uxrom => false,
        };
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

    /// `rom` is an iNES image. It must outlive the `Cartridge`.
    pub fn load(rom: []const u8, memory: *Memory) CartridgeError!Cartridge {
        const ines = try INes.parse(rom);
        const ppu = ppu_memory.PpuMemory.init(ines.chr_rom, &memory.chr_ram, &memory.vram, ines.mirroring());
        return switch (ines.mapper_id()) {
            0 => .{ .nrom = NROM.from_ines(&ines, ppu) },
            2 => .{ .uxrom = UXROM.from_ines(&ines, ppu) },
            4 => .{ .mmc3 = MMC3.from_ines(&ines, ppu, &memory.prg_ram) },
            else => {
                std.log.err("Unsupported mapper with ID: {d}", .{ines.mapper_id()});
                return CartridgeError.UnsupportedMapper;
            },
        };
    }
};
