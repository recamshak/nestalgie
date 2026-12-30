const std = @import("std");
const NROM = @import("mapper/nrom.zig").NROM;
const UXROM = @import("mapper/uxrom.zig").UXROM;
const CNROM = @import("mapper/cnrom.zig").CNROM;
const AXROM = @import("mapper/axrom.zig").AXROM;
const MMC3 = @import("mapper/mmc3.zig").MMC3;
const ppu_memory = @import("mapper/ppu_memory.zig");
const PpuMemory = ppu_memory.PpuMemory;
const prg_memory = @import("mapper/prg_memory.zig");
const PrgRam = prg_memory.PrgRam;
const PrgWindow = prg_memory.PrgWindow;
const PrgWindows = prg_memory.PrgWindows;
const INes = @import("ines.zig");

pub const CartridgeError = error{UnsupportedMapper} || INes.ParseError;

/// Length of the longest mapper state, which is the one of MMC3.
const mapper_state_len = 14;

pub const Cartridge = struct {
    mapper: Mapper,
    /// PRG-ROM and PRG-RAM as currently mapped. Only a mapper register write changes the mapping.
    prg_windows: PrgWindows,
    /// Pattern tables and nametables as currently mapped. Only a mapper register write changes the mapping.
    ppu_memory: PpuMemory,

    /// A mapper with PRG-RAM has the field `prg_ram`, and maps it at $6000 in `prgWindows`.
    const Mapper = union(enum) {
        nrom: NROM,
        uxrom: UXROM,
        cnrom: CNROM,
        mmc3: MMC3,
        axrom: AXROM,
    };

    /// RAM used by the cartridge. It must outlive the `Cartridge`.
    pub const Memory = struct {
        chr_ram: [ppu_memory.chr_size]u8 = @splat(0),
        vram: [ppu_memory.vram_size]u8 = @splat(0),
        prg_ram: PrgRam = @splat(0),
    };

    /// Reads $6000-$FFFF.
    pub inline fn readPrg(self: *const Cartridge, address: u16) u8 {
        return self.prgWindow(address)[address % prg_memory.prg_window_size];
    }

    /// The 8 KB window that contains `address`, which is in $6000-$FFFF.
    pub inline fn prgWindow(self: *const Cartridge, address: u16) PrgWindow {
        // Subtracting after the division lets the compiler fold the subtraction into the offset of the load.
        const first_window = prg_memory.prg_windows_start / prg_memory.prg_window_size;
        return self.prg_windows[address / prg_memory.prg_window_size - first_window];
    }

    /// Writes a mapper register at $8000-$FFFF.
    pub fn write_u8(self: *Cartridge, address: u16, value: u8) void {
        switch (self.mapper) {
            .mmc3 => |*mmc3| mmc3.write_u8(address, value, &self.prg_windows, &self.ppu_memory),
            .uxrom => |*uxrom| uxrom.write_u8(value, &self.prg_windows),
            .axrom => |*axrom| axrom.write_u8(value, &self.prg_windows, &self.ppu_memory),
            .cnrom => |*cnrom| cnrom.write_u8(value, &self.ppu_memory),
            .nrom => {},
        }
    }

    /// Writes to $6000-$7FFF. Ignored when the cartridge has no PRG-RAM.
    pub fn writePrgRam(self: *Cartridge, address: u16, value: u8) void {
        if (self.prgRam()) |prg_ram| prg_ram[address % prg_ram.len] = value;
    }

    /// Null when the cartridge has no PRG-RAM.
    fn prgRam(self: *const Cartridge) ?*PrgRam {
        return switch (self.mapper) {
            inline else => |*mapper| if (@hasField(@TypeOf(mapper.*), "prg_ram")) mapper.prg_ram else null,
        };
    }

    /// Leaves out the memories. The state of every mapper takes the same number of bytes.
    pub fn transferState(self: *Cartridge, stream: anytype) !void {
        var mirroring = self.ppu_memory.currentMirroring();
        try stream.values(.{&mirroring});
        const mapper_state_end = stream.position + mapper_state_len;
        switch (self.mapper) {
            .nrom => {},
            inline else => |*mapper| try mapper.transferState(stream),
        }
        stream.skip(mapper_state_end - stream.position);
        if (@TypeOf(stream.*).is_decoder) self.restoreMapping(mirroring);
    }

    fn restoreMapping(self: *Cartridge, mirroring: ppu_memory.Mirroring) void {
        self.prg_windows = switch (self.mapper) {
            inline else => |*mapper| mapper.prgWindows(),
        };
        switch (self.mapper) {
            inline .cnrom, .mmc3 => |*mapper| mapper.mapChrWindows(&self.ppu_memory),
            .nrom, .uxrom, .axrom => {},
        }
        self.ppu_memory.setMirroring(mirroring);
    }

    pub const memories_len = @sizeOf(Memory);

    /// Transfers `memories_len` bytes. Those of a memory that the cartridge does not have stay unused.
    pub fn transferMemories(self: *Cartridge, stream: anytype) void {
        stream.memory(self.ppu_memory.vram);
        if (self.ppu_memory.chrRam()) |chr_ram| stream.memory(chr_ram) else stream.skip(ppu_memory.chr_size);
        if (self.prgRam()) |prg_ram| stream.memory(prg_ram) else stream.skip(@sizeOf(PrgRam));
    }

    /// Clears the memories that the cartridge has.
    pub fn clearMemories(self: *Cartridge) void {
        @memset(self.ppu_memory.vram, 0);
        if (self.ppu_memory.chrRam()) |chr_ram| @memset(chr_ram, 0);
        if (self.prgRam()) |prg_ram| @memset(prg_ram, 0);
    }

    /// The PPU calls this once per scanline that fetches patterns.
    pub fn clockScanlineCounter(self: *Cartridge) void {
        switch (self.mapper) {
            .mmc3 => |*mmc3| mmc3.clockScanlineCounter(),
            .nrom, .uxrom, .cnrom, .axrom => {},
        }
    }

    pub fn irq(self: *const Cartridge) bool {
        return switch (self.mapper) {
            .mmc3 => |*mmc3| mmc3.irq(),
            .nrom, .uxrom, .cnrom, .axrom => false,
        };
    }

    /// `rom` is an iNES image. It must outlive the `Cartridge`. The contents of `memory` do not change, because they can
    /// still belong to a running game.
    pub fn load(rom: []const u8, memory: *Memory) CartridgeError!Cartridge {
        const ines = try INes.parse(rom);
        const mapper: Mapper = switch (ines.mapper_number) {
            0 => .{ .nrom = .{ .prg_rom = ines.prg_rom } },
            2 => .{ .uxrom = .{ .prg_rom = ines.prg_rom } },
            3 => .{ .cnrom = .{ .prg_rom = ines.prg_rom } },
            4 => .{ .mmc3 = .{ .prg_rom = ines.prg_rom, .prg_ram = &memory.prg_ram } },
            7 => .{ .axrom = .{ .prg_rom = ines.prg_rom } },
            else => return CartridgeError.UnsupportedMapper,
        };
        const mirroring = if (mapper == .axrom) AXROM.power_on_mirroring else ines.mirroring;
        return .{
            .mapper = mapper,
            .prg_windows = switch (mapper) {
                inline else => |*m| m.prgWindows(),
            },
            .ppu_memory = .init(ines.chr_rom, &memory.chr_ram, &memory.vram, mirroring),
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
    for (expected, cartridge.prg_windows[1..]) |bank, window| try std.testing.expectEqual(bank, window[0]);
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

test "CNROM switches 8 KB of CHR-ROM and keeps PRG-ROM fixed" {
    const chr_bank_count = 4;
    var chr_rom: [chr_bank_count * ppu_memory.chr_size]u8 = undefined;
    for (&chr_rom, 0..) |*byte, offset| byte.* = @intCast(offset / ppu_memory.chr_window_size);
    var rom = buildRomWithNumberedBanks(3, 2) ++ chr_rom;
    rom[5] = chr_bank_count;
    var memory: Cartridge.Memory = .{};
    var cartridge = try Cartridge.load(&rom, &memory);

    // Bank 7 wraps around to bank 3.
    const cases = [_]struct { value: u8, bank: u8 }{ .{ .value = 2, .bank = 2 }, .{ .value = 7, .bank = 3 }, .{ .value = 0, .bank = 0 } };
    for (cases) |case| {
        cartridge.write_u8(0x8000, case.value);
        try std.testing.expectEqual(case.bank * 8, cartridge.ppu_memory.read(0x0000));
        try std.testing.expectEqual(case.bank * 8 + 7, cartridge.ppu_memory.read(0x1FFF));
        try expectPrgRomBanks(.{ 0, 1, 2, 3 }, &cartridge);
    }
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

test "AxROM switches 32 KB of PRG-ROM and starts with the first bank" {
    var memory: Cartridge.Memory = .{};
    const rom = buildRomWithNumberedBanks(7, 8);
    var cartridge = try Cartridge.load(&rom, &memory);
    try expectPrgRomBanks(.{ 0, 1, 2, 3 }, &cartridge);

    cartridge.write_u8(0x8000, 2);
    try expectPrgRomBanks(.{ 8, 9, 10, 11 }, &cartridge);
    // Bank 7 wraps around to bank 3.
    cartridge.write_u8(0xFFFF, 7);
    try expectPrgRomBanks(.{ 12, 13, 14, 15 }, &cartridge);
}

test "bit 4 of the AxROM register selects the nametable that fills the screen, whatever the iNES header says" {
    for ([_]u8{ 0, 1 }) |header_nametable_arrangement| {
        var memory: Cartridge.Memory = .{};
        memory.vram[0] = 1;
        memory.vram[ppu_memory.vram_size / 2] = 2;
        var rom = buildRomWithNumberedBanks(7, 4);
        rom[6] |= header_nametable_arrangement;
        var cartridge = try Cartridge.load(&rom, &memory);
        try expectNametables(1, &cartridge);

        cartridge.write_u8(0x8000, 0x11);
        try expectNametables(2, &cartridge);
        try expectPrgRomBanks(.{ 4, 5, 6, 7 }, &cartridge);
        cartridge.write_u8(0x8000, 0x01);
        try expectNametables(1, &cartridge);
    }
}

/// `expected` is the first byte of all four nametables.
fn expectNametables(expected: u8, cartridge: *const Cartridge) !void {
    for ([_]u16{ 0x2000, 0x2400, 0x2800, 0x2C00 }) |address| {
        try std.testing.expectEqual(expected, cartridge.ppu_memory.read(address));
    }
}
