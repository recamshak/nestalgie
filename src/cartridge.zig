const std = @import("std");
const NROM = @import("mapper/nrom.zig").NROM;
const UXROM = @import("mapper/uxrom.zig").UXROM;
const MMC3 = @import("mapper/mmc3.zig").MMC3;
const PrgRam = @import("mapper/mmc3.zig").PrgRam;
const ppu_memory = @import("mapper/ppu_memory.zig");
const PpuMemory = ppu_memory.PpuMemory;
const prg_memory = @import("mapper/prg_memory.zig");
const PrgWindows = prg_memory.PrgWindows;
const INes = @import("ines.zig");

pub const CartridgeError = error{UnsupportedMapper} || INes.ParseError;

pub const Cartridge = struct {
    mapper: Mapper,
    /// Pattern tables and nametables as currently mapped. Only a mapper register write changes the mapping.
    ppu_memory: PpuMemory,

    const Mapper = union(enum) {
        nrom: NROM,
        uxrom: UXROM,
        mmc3: MMC3,
    };

    /// RAM used by the cartridge. It must outlive the `Cartridge`.
    pub const Memory = struct {
        chr_ram: [ppu_memory.chr_size]u8 = @splat(0),
        vram: [ppu_memory.vram_size]u8 = @splat(0),
        prg_ram: PrgRam = @splat(0),
    };

    /// A mapper write can change the mapping.
    pub fn prgWindows(self: *const Cartridge) PrgWindows {
        return switch (self.mapper) {
            inline else => |*m| m.prgWindows(),
        };
    }

    /// Writes a mapper register at $8000-$FFFF.
    pub fn write_u8(self: *Cartridge, address: u16, value: u8) void {
        switch (self.mapper) {
            .mmc3 => |*mmc3| mmc3.write_u8(address, value, &self.ppu_memory),
            inline .nrom, .uxrom => |*m| m.write_u8(address, value),
        }
    }

    /// Writes to $6000-$7FFF.
    pub fn writePrgRam(self: *Cartridge, address: u16, value: u8) void {
        switch (self.mapper) {
            .mmc3 => |*mmc3| mmc3.writePrgRam(address, value),
            .nrom, .uxrom => {},
        }
    }

    /// The PPU calls this once per scanline that fetches patterns.
    pub fn clockScanlineCounter(self: *Cartridge) void {
        switch (self.mapper) {
            .mmc3 => |*mmc3| mmc3.clockScanlineCounter(),
            .nrom, .uxrom => {},
        }
    }

    pub fn irq(self: *const Cartridge) bool {
        return switch (self.mapper) {
            .mmc3 => |*mmc3| mmc3.irq(),
            .nrom, .uxrom => false,
        };
    }

    /// `rom` is an iNES image. It must outlive the `Cartridge`.
    pub fn load(rom: []const u8, memory: *Memory) CartridgeError!Cartridge {
        const ines = try INes.parse(rom);
        const mapper: Mapper = switch (ines.mapper_id()) {
            0 => .{ .nrom = NROM.from_ines(&ines) },
            2 => .{ .uxrom = UXROM.from_ines(&ines) },
            4 => .{ .mmc3 = MMC3.from_ines(&ines, &memory.prg_ram) },
            else => {
                std.log.err("Unsupported mapper with ID: {d}", .{ines.mapper_id()});
                return CartridgeError.UnsupportedMapper;
            },
        };
        return .{
            .mapper = mapper,
            .ppu_memory = .init(ines.chr_rom, &memory.chr_ram, &memory.vram, ines.mirroring()),
        };
    }
};

const buildRom = @import("test_harness.zig").buildRom;

/// Every 8 KB PRG bank of the image starts with its own index.
fn buildRomWithNumberedBanks(comptime mapper_id: u8, comptime prg_bank_count: u8) @TypeOf(buildRom(mapper_id, prg_bank_count, &.{})) {
    var rom = buildRom(mapper_id, prg_bank_count, &.{});
    const prg_rom = rom[16..];
    for (0..prg_rom.len / prg_memory.prg_window_size) |bank| prg_rom[bank * prg_memory.prg_window_size] = @intCast(bank);
    return rom;
}

/// `expected` holds the banks at $8000, $A000, $C000 and $E000.
fn expectPrgRomBanks(expected: [4]u8, cartridge: *const Cartridge) !void {
    for (expected, cartridge.prgWindows()[1..]) |bank, window| try std.testing.expectEqual(bank, window[0]);
}

test "NROM maps 32 KB in order and mirrors 16 KB, and ignores register writes" {
    var memory: Cartridge.Memory = .{};
    const rom_32k = buildRomWithNumberedBanks(0, 2);
    var cartridge = try Cartridge.load(&rom_32k, &memory);
    cartridge.write_u8(0x8000, 1);
    try expectPrgRomBanks(.{ 0, 1, 2, 3 }, &cartridge);

    const rom_16k = buildRomWithNumberedBanks(0, 1);
    cartridge = try Cartridge.load(&rom_16k, &memory);
    try expectPrgRomBanks(.{ 0, 1, 0, 1 }, &cartridge);
}

test "UxROM switches 16 KB at $8000 and keeps the last 16 KB at $C000" {
    var memory: Cartridge.Memory = .{};
    const rom = buildRomWithNumberedBanks(2, 4);
    var cartridge = try Cartridge.load(&rom, &memory);
    try expectPrgRomBanks(.{ 0, 1, 6, 7 }, &cartridge);

    cartridge.write_u8(0x8000, 2);
    try expectPrgRomBanks(.{ 4, 5, 6, 7 }, &cartridge);
    // Bank 5 wraps around to bank 1.
    cartridge.write_u8(0xFFFF, 5);
    try expectPrgRomBanks(.{ 2, 3, 6, 7 }, &cartridge);
}

test "bit 6 of the MMC3 bank select swaps the switchable PRG bank at $8000 with the fixed one at $C000" {
    var memory: Cartridge.Memory = .{};
    const rom = buildRomWithNumberedBanks(4, 4);
    var cartridge = try Cartridge.load(&rom, &memory);
    try expectPrgRomBanks(.{ 0, 1, 6, 7 }, &cartridge);

    cartridge.write_u8(0x8000, 6);
    cartridge.write_u8(0x8001, 3);
    cartridge.write_u8(0x8000, 7);
    // Bank 12 wraps around to bank 4.
    cartridge.write_u8(0x8001, 12);
    try expectPrgRomBanks(.{ 3, 4, 6, 7 }, &cartridge);

    cartridge.write_u8(0x8000, 0x40);
    try expectPrgRomBanks(.{ 6, 4, 3, 7 }, &cartridge);
}
