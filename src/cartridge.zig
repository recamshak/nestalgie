const std = @import("std");
const NROM = @import("mapper/nrom.zig").NROM;
const MMC1 = @import("mapper/mmc1.zig").MMC1;
const UXROM = @import("mapper/uxrom.zig").UXROM;
const CNROM = @import("mapper/cnrom.zig").CNROM;
const AXROM = @import("mapper/axrom.zig").AXROM;
const MMC3 = @import("mapper/mmc3.zig").MMC3;
const VRC2b = @import("mapper/vrc2b.zig").VRC2b;
const TC0690 = @import("mapper/tc0690.zig").TC0690;
const VRC6a = @import("mapper/vrc6a.zig").VRC6a;
const ppu_memory = @import("mapper/ppu_memory.zig");
const PpuMemory = ppu_memory.PpuMemory;
const prg_memory = @import("mapper/prg_memory.zig");
const PrgRam = prg_memory.PrgRam;
const PrgWindow = prg_memory.PrgWindow;
const PrgWindows = prg_memory.PrgWindows;
const INes = @import("ines.zig");

pub const CartridgeError = error{UnsupportedMapper} || INes.ParseError;

pub const Cartridge = struct {
    mapper: Mapper,
    /// PRG-ROM and PRG-RAM as currently mapped. Only a mapper register write changes the mapping.
    prg_windows: PrgWindows,
    /// Pattern tables and nametables as currently mapped. Only a mapper register write changes the mapping.
    ppu_memory: PpuMemory,

    /// A mapper with PRG-RAM has the field `prg_ram`, and maps it at $6000 in `prgWindows`.
    pub const Mapper = union(enum) {
        nrom: NROM,
        mmc1: MMC1,
        uxrom: UXROM,
        cnrom: CNROM,
        mmc3: MMC3,
        axrom: AXROM,
        vrc2b: VRC2b,
        tc0690: TC0690,
        vrc6a: VRC6a,

        fn powerOn(name: MapperName, prg_rom: []const u8, prg_ram: *PrgRam) Mapper {
            switch (name) {
                inline else => |comptime_name| {
                    const Payload = @FieldType(Mapper, @tagName(comptime_name));
                    return @unionInit(Mapper, @tagName(comptime_name), if (@hasField(Payload, "prg_ram"))
                        .{ .prg_rom = prg_rom, .prg_ram = prg_ram }
                    else
                        .{ .prg_rom = prg_rom });
                },
            }
        }
    };

    pub const MapperName = std.meta.Tag(Mapper);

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
            .mmc1 => |*mmc1| mmc1.write_u8(address, value, &self.prg_windows, &self.ppu_memory),
            .mmc3 => |*mmc3| mmc3.write_u8(address, value, &self.prg_windows, &self.ppu_memory),
            .vrc2b => |*vrc2b| vrc2b.write_u8(address, value, &self.prg_windows, &self.ppu_memory),
            .tc0690 => |*tc0690| tc0690.write_u8(address, value, &self.prg_windows, &self.ppu_memory),
            .vrc6a => |*vrc6a| vrc6a.write_u8(address, value, &self.prg_windows, &self.ppu_memory),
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

    /// Leaves out the memories. The length depends only on the mapper.
    pub fn transferState(self: *Cartridge, stream: anytype) !void {
        var derived = .{ .mirroring = self.ppu_memory.currentMirroring() };
        try stream.fields(&derived, .{.mirroring});
        try stream.fields(self, .{.mapper});
        if (@TypeOf(stream.*).is_decoder) self.restoreMapping(derived.mirroring);
    }

    fn restoreMapping(self: *Cartridge, mirroring: ppu_memory.Mirroring) void {
        self.prg_windows = switch (self.mapper) {
            inline else => |*mapper| mapper.prgWindows(),
        };
        switch (self.mapper) {
            inline .mmc1, .cnrom, .mmc3, .vrc2b, .tc0690, .vrc6a => |*mapper| mapper.mapChrWindows(&self.ppu_memory),
            .nrom, .uxrom, .axrom => {},
        }
        self.ppu_memory.setMirroring(mirroring);
    }

    /// Transfers the same number of bytes for every cartridge. Those of a memory that the cartridge does not have stay unused.
    pub fn transferMemories(self: *Cartridge, stream: anytype) void {
        stream.memory("vram", ppu_memory.vram_size, self.ppu_memory.vram);
        stream.memory("chr_ram", ppu_memory.chr_size, self.ppu_memory.chrRam());
        stream.memory("prg_ram", @sizeOf(PrgRam), self.prgRam());
    }

    /// Clears the memories that the cartridge has.
    pub fn clearMemories(self: *Cartridge) void {
        @memset(self.ppu_memory.vram, 0);
        if (self.ppu_memory.chrRam()) |chr_ram| @memset(chr_ram, 0);
        if (self.prgRam()) |prg_ram| @memset(prg_ram, 0);
    }

    /// Must be called once per scanline that fetches patterns. `elapsed_cycles` are the whole CPU cycles that the CPU has
    /// already run since the clock.
    pub fn clockScanlineCounter(self: *Cartridge, elapsed_cycles: u32) void {
        switch (self.mapper) {
            .mmc3 => |*mmc3| mmc3.clockScanlineCounter(),
            .tc0690 => |*tc0690| tc0690.clockScanlineCounter(elapsed_cycles),
            .nrom, .mmc1, .uxrom, .cnrom, .axrom, .vrc2b, .vrc6a => {},
        }
    }

    /// Whether `runCpuCycles` has an effect with this mapper.
    pub inline fn countsCpuCycles(self: *const Cartridge) bool {
        return switch (self.mapper) {
            .tc0690, .vrc6a => true,
            .nrom, .mmc1, .uxrom, .cnrom, .axrom, .mmc3, .vrc2b => false,
        };
    }

    pub inline fn runCpuCycles(self: *Cartridge, cycles: u32) void {
        switch (self.mapper) {
            .vrc6a => |*vrc6a| vrc6a.irq_counter.runCpuCycles(cycles),
            .tc0690 => |*tc0690| tc0690.runCpuCycles(cycles),
            .nrom, .mmc1, .uxrom, .cnrom, .axrom, .mmc3, .vrc2b => {},
        }
    }

    /// CPU cycles until `irq` changes by itself. Always positive. Null when it does not change before the next register write
    /// or clock of the scanline counter.
    pub inline fn cyclesUntilIrq(self: *const Cartridge) ?u32 {
        return switch (self.mapper) {
            .vrc6a => |*vrc6a| vrc6a.irq_counter.cyclesUntilOverflow(),
            .tc0690 => |*tc0690| tc0690.cyclesUntilIrq(),
            .nrom, .mmc1, .uxrom, .cnrom, .axrom, .mmc3, .vrc2b => null,
        };
    }

    pub fn irq(self: *const Cartridge) bool {
        return switch (self.mapper) {
            inline .mmc3, .tc0690, .vrc6a => |*mapper| mapper.irq(),
            .nrom, .mmc1, .uxrom, .cnrom, .axrom, .vrc2b => false,
        };
    }

    pub fn hasAudio(self: *const Cartridge) bool {
        return switch (self.mapper) {
            .vrc6a => true,
            .nrom, .mmc1, .uxrom, .cnrom, .axrom, .mmc3, .vrc2b, .tc0690 => false,
        };
    }

    /// Runs the sound channels of the cartridge and returns the sum of `audioLevel` over `cycles` CPU cycles.
    pub fn advanceAudio(self: *Cartridge, cycles: u32) u32 {
        return switch (self.mapper) {
            .vrc6a => |*vrc6a| vrc6a.audio.advance(cycles),
            .nrom, .mmc1, .uxrom, .cnrom, .axrom, .mmc3, .vrc2b, .tc0690 => 0,
        };
    }

    /// Level of `ChannelLevels.cartridge`.
    pub fn audioLevel(self: *const Cartridge) u32 {
        return switch (self.mapper) {
            .vrc6a => |*vrc6a| vrc6a.audio.level(),
            .nrom, .mmc1, .uxrom, .cnrom, .axrom, .mmc3, .vrc2b, .tc0690 => 0,
        };
    }

    /// `rom` is an iNES image. It must outlive the `Cartridge`. The contents of `memory` do not change, because they can
    /// still belong to a running game.
    pub fn load(rom: []const u8, memory: *Memory) CartridgeError!Cartridge {
        const ines = try INes.parse(rom);
        const mapper: Mapper = .powerOn(try mapperWithNumber(ines.mapper_number), ines.prg_rom, &memory.prg_ram);
        const mirroring = if (mapper == .axrom) AXROM.power_on_mirroring else ines.mirroring;
        return .{
            .mapper = mapper,
            .prg_windows = switch (mapper) {
                inline else => |*m| m.prgWindows(),
            },
            .ppu_memory = .init(ines.chr_rom, &memory.chr_ram, &memory.vram, mirroring),
        };
    }

    /// Fails like `load` does. `rom` is an iNES image.
    pub fn mapperOf(rom: []const u8) CartridgeError!MapperName {
        return mapperWithNumber((try INes.parse(rom)).mapper_number);
    }

    fn mapperWithNumber(ines_mapper_number: u8) error{UnsupportedMapper}!MapperName {
        return switch (ines_mapper_number) {
            0 => .nrom,
            1 => .mmc1,
            2 => .uxrom,
            3 => .cnrom,
            4 => .mmc3,
            7 => .axrom,
            23 => .vrc2b,
            24 => .vrc6a,
            48 => .tc0690,
            else => error.UnsupportedMapper,
        };
    }

    /// Only the layout of its state is valid. It has no PRG-ROM to map or to read.
    pub fn withoutRom(mapper: MapperName, memory: *Memory) Cartridge {
        return .{
            .mapper = .powerOn(mapper, &.{}, &memory.prg_ram),
            .prg_windows = undefined,
            .ppu_memory = .init(&.{}, &memory.chr_ram, &memory.vram, .horizontal),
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
    numberChrBanks(&chr_rom);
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
        numberNametables(&memory);
        var rom = buildRomWithNumberedBanks(7, 4);
        rom[6] |= header_nametable_arrangement;
        var cartridge = try Cartridge.load(&rom, &memory);
        try expectNametables(@splat(1), &cartridge);

        cartridge.write_u8(0x8000, 0x11);
        try expectNametables(@splat(2), &cartridge);
        try expectPrgRomBanks(.{ 4, 5, 6, 7 }, &cartridge);
        cartridge.write_u8(0x8000, 0x01);
        try expectNametables(@splat(1), &cartridge);
    }
}

/// Loads an MMC1 register with five writes, lowest bit first.
fn writeMmc1Register(cartridge: *Cartridge, address: u16, value: u5) void {
    for (0..5) |bit| cartridge.write_u8(address, value >> @intCast(bit) & 1);
}

test "the fifth write loads an MMC1 register, and its address selects which one" {
    var memory: Cartridge.Memory = .{};
    const rom = buildRomWithNumberedBanks(1, 8);
    var cartridge = try Cartridge.load(&rom, &memory);
    try expectPrgRomBanks(.{ 0, 1, 14, 15 }, &cartridge);

    // Bank 6, lowest bit first. The bits between bit 0 and bit 7 are ignored.
    for ([_]u8{ 0x7E, 0x01, 0x7F, 0x00 }) |value| cartridge.write_u8(0x8000, value);
    try expectPrgRomBanks(.{ 0, 1, 14, 15 }, &cartridge);
    cartridge.write_u8(0xFFFF, 0);
    try expectPrgRomBanks(.{ 12, 13, 14, 15 }, &cartridge);

    writeMmc1Register(&cartridge, 0xE000, 1);
    try expectPrgRomBanks(.{ 2, 3, 14, 15 }, &cartridge);
}

test "a write with bit 7 set clears the MMC1 shift register and fixes the last PRG bank, and changes nothing else" {
    var memory: Cartridge.Memory = .{};
    numberChrBanks(&memory.chr_ram);
    numberNametables(&memory);
    const rom = buildRomWithNumberedBanks(1, 8);
    var cartridge = try Cartridge.load(&rom, &memory);
    writeMmc1Register(&cartridge, 0x8000, 0b1_00_10); // 4 KB CHR banks, 32 KB PRG banks, vertical mirroring
    writeMmc1Register(&cartridge, 0xA000, 1);
    writeMmc1Register(&cartridge, 0xE000, 2);
    try expectPrgRomBanks(.{ 4, 5, 6, 7 }, &cartridge);

    for (0..3) |_| cartridge.write_u8(0xE000, 1);
    cartridge.write_u8(0xE000, 0x81);
    try expectPrgRomBanks(.{ 4, 5, 14, 15 }, &cartridge);
    try expectChrBanks(.{ 4, 5, 6, 7, 0, 1, 2, 3 }, &cartridge);
    try expectNametables(.{ 1, 2, 1, 2 }, &cartridge);

    writeMmc1Register(&cartridge, 0xE000, 3);
    try expectPrgRomBanks(.{ 6, 7, 14, 15 }, &cartridge);
    // Loading the control register maps the CHR banks again.
    writeMmc1Register(&cartridge, 0x8000, 0b1_11_10);
    try expectChrBanks(.{ 4, 5, 6, 7, 0, 1, 2, 3 }, &cartridge);
}

test "bits 2 and 3 of the MMC1 control register select the PRG banking" {
    const cases = [_]struct { control: u5, prg_bank: u5, windows: [4]u8 }{
        // The low bit of a 32 KB bank number is ignored.
        .{ .control = 0b0_00_00, .prg_bank = 5, .windows = .{ 8, 9, 10, 11 } },
        .{ .control = 0b0_01_00, .prg_bank = 5, .windows = .{ 8, 9, 10, 11 } },
        .{ .control = 0b0_10_00, .prg_bank = 5, .windows = .{ 0, 1, 10, 11 } },
        .{ .control = 0b0_11_00, .prg_bank = 5, .windows = .{ 10, 11, 14, 15 } },
        // Bank 13 wraps around to bank 5. Bit 4 is not part of the bank number.
        .{ .control = 0b0_00_00, .prg_bank = 0x1D, .windows = .{ 8, 9, 10, 11 } },
        .{ .control = 0b0_10_00, .prg_bank = 0x1D, .windows = .{ 0, 1, 10, 11 } },
        .{ .control = 0b0_11_00, .prg_bank = 0x1D, .windows = .{ 10, 11, 14, 15 } },
    };
    var memory: Cartridge.Memory = .{};
    const rom = buildRomWithNumberedBanks(1, 8);
    for (cases) |case| {
        var cartridge = try Cartridge.load(&rom, &memory);
        writeMmc1Register(&cartridge, 0xE000, case.prg_bank);
        writeMmc1Register(&cartridge, 0x8000, case.control);
        try expectPrgRomBanks(case.windows, &cartridge);
    }
}

test "bit 4 of the MMC1 control register selects 8 KB or 4 KB banks of CHR-ROM and CHR-RAM" {
    var chr_rom: [4 * ppu_memory.chr_size]u8 = undefined;
    numberChrBanks(&chr_rom);
    var rom_with_chr_rom = buildRomWithNumberedBanks(1, 2) ++ chr_rom;
    rom_with_chr_rom[5] = 4;
    const rom_with_chr_ram = buildRomWithNumberedBanks(1, 2);
    var memory: Cartridge.Memory = .{};
    numberChrBanks(&memory.chr_ram);

    const cases = [_]struct { rom: []const u8, control: u5, chr_banks: [2]u5, windows: [8]u8 }{
        // The low bit of an 8 KB bank number is ignored.
        .{ .rom = &rom_with_chr_rom, .control = 0b0_11_00, .chr_banks = .{ 5, 2 }, .windows = .{ 16, 17, 18, 19, 20, 21, 22, 23 } },
        .{ .rom = &rom_with_chr_rom, .control = 0b1_11_00, .chr_banks = .{ 5, 2 }, .windows = .{ 20, 21, 22, 23, 8, 9, 10, 11 } },
        // Banks 9 and 31 wrap around to banks 1 and 7.
        .{ .rom = &rom_with_chr_rom, .control = 0b1_11_00, .chr_banks = .{ 9, 31 }, .windows = .{ 4, 5, 6, 7, 28, 29, 30, 31 } },
        .{ .rom = &rom_with_chr_ram, .control = 0b0_11_00, .chr_banks = .{ 3, 1 }, .windows = .{ 0, 1, 2, 3, 4, 5, 6, 7 } },
        .{ .rom = &rom_with_chr_ram, .control = 0b1_11_00, .chr_banks = .{ 3, 2 }, .windows = .{ 4, 5, 6, 7, 0, 1, 2, 3 } },
    };
    for (cases) |case| {
        var cartridge = try Cartridge.load(case.rom, &memory);
        writeMmc1Register(&cartridge, 0xA000, case.chr_banks[0]);
        writeMmc1Register(&cartridge, 0xC000, case.chr_banks[1]);
        writeMmc1Register(&cartridge, 0x8000, case.control);
        try expectChrBanks(case.windows, &cartridge);
    }
}

test "bits 0 and 1 of the MMC1 control register select the nametable mirroring" {
    var memory: Cartridge.Memory = .{};
    numberNametables(&memory);
    const rom = buildRomWithNumberedBanks(1, 2);
    var cartridge = try Cartridge.load(&rom, &memory);
    const cases = [_][4]u8{ .{ 1, 1, 1, 1 }, .{ 2, 2, 2, 2 }, .{ 1, 2, 1, 2 }, .{ 1, 1, 2, 2 } };
    for (cases, 0..) |nametables, mirroring| {
        writeMmc1Register(&cartridge, 0x8000, 0b0_11_00 | @as(u5, @intCast(mirroring)));
        try expectNametables(nametables, &cartridge);
    }
}

test "VRC2b switches 8 KB of PRG-ROM at $8000 and $A000 and keeps the last 16 KB at $C000" {
    var memory: Cartridge.Memory = .{};
    const rom = buildRomWithNumberedBanks(23, 8);
    var cartridge = try Cartridge.load(&rom, &memory);
    try expectPrgRomBanks(.{ 0, 1, 14, 15 }, &cartridge);

    cartridge.write_u8(0x8FFF, 13);
    try expectPrgRomBanks(.{ 13, 1, 14, 15 }, &cartridge);
    // Bank 23 wraps around to bank 7.
    cartridge.write_u8(0xAFFF, 23);
    try expectPrgRomBanks(.{ 13, 7, 14, 15 }, &cartridge);
}

test "VRC2b loads the low and the high half of each 1 KB CHR bank number separately" {
    var chr_rom: [16 * ppu_memory.chr_size]u8 = undefined;
    numberChrBanks(&chr_rom);
    var rom = buildRomWithNumberedBanks(23, 2) ++ chr_rom;
    rom[5] = 16;
    var memory: Cartridge.Memory = .{};
    var cartridge = try Cartridge.load(&rom, &memory);
    try expectChrBanks(.{ 0, 1, 2, 3, 4, 5, 6, 7 }, &cartridge);

    const RegisterWrite = struct { address: u16, value: u8 };
    // The upper four bits of a value and the bits 2 to 11 of an address are ignored.
    const low_halves = [_]RegisterWrite{
        .{ .address = 0xB000, .value = 0xF8 },
        .{ .address = 0xB002, .value = 0x9 },
        .{ .address = 0xC000, .value = 0xA },
        .{ .address = 0xC002, .value = 0xB },
        .{ .address = 0xD000, .value = 0xC },
        .{ .address = 0xD002, .value = 0xD },
        .{ .address = 0xE000, .value = 0xE },
        .{ .address = 0xEFFE, .value = 0xF },
    };
    for (low_halves) |write| cartridge.write_u8(write.address, write.value);
    try expectChrBanks(.{ 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F }, &cartridge);

    // Bank $8F wraps around to bank $0F.
    const high_halves = [_]RegisterWrite{
        .{ .address = 0xB001, .value = 0xF1 },
        .{ .address = 0xB003, .value = 2 },
        .{ .address = 0xC001, .value = 3 },
        .{ .address = 0xC003, .value = 4 },
        .{ .address = 0xD001, .value = 5 },
        .{ .address = 0xD003, .value = 6 },
        .{ .address = 0xE001, .value = 7 },
        .{ .address = 0xEFFF, .value = 8 },
    };
    for (high_halves) |write| cartridge.write_u8(write.address, write.value);
    try expectChrBanks(.{ 0x18, 0x29, 0x3A, 0x4B, 0x5C, 0x6D, 0x7E, 0x0F }, &cartridge);
}

test "bit 0 of the VRC2b register at $9000 selects the nametable mirroring" {
    var memory: Cartridge.Memory = .{};
    numberNametables(&memory);
    const rom = buildRomWithNumberedBanks(23, 2);
    var cartridge = try Cartridge.load(&rom, &memory);
    for ([_]u16{ 0x9000, 0x9FFF }, [_]u8{ 0xFF, 0xFE }, [_][4]u8{ .{ 1, 1, 2, 2 }, .{ 1, 2, 1, 2 } }) |address, value, nametables| {
        cartridge.write_u8(address, value);
        try expectNametables(nametables, &cartridge);
    }
}

test "TC0690 switches 8 KB of PRG-ROM at $8000 and $A000 and keeps the last 16 KB at $C000" {
    var memory: Cartridge.Memory = .{};
    const rom = buildRomWithNumberedBanks(48, 8);
    var cartridge = try Cartridge.load(&rom, &memory);
    try expectPrgRomBanks(.{ 0, 1, 14, 15 }, &cartridge);

    // Bits 2 to 12 of an address are ignored.
    cartridge.write_u8(0x9FFC, 13);
    try expectPrgRomBanks(.{ 13, 1, 14, 15 }, &cartridge);
    // Bank 23 wraps around to bank 7.
    cartridge.write_u8(0x9FFD, 23);
    try expectPrgRomBanks(.{ 13, 7, 14, 15 }, &cartridge);
}

test "TC0690 switches 2 KB of CHR-ROM in units of 2 KB at $0000 and $0800, and 1 KB from $1000" {
    var chr_rom: [16 * ppu_memory.chr_size]u8 = undefined;
    numberChrBanks(&chr_rom);
    var rom = buildRomWithNumberedBanks(48, 2) ++ chr_rom;
    rom[5] = 16;
    var memory: Cartridge.Memory = .{};
    var cartridge = try Cartridge.load(&rom, &memory);
    try expectChrBanks(.{ 0, 1, 2, 3, 4, 5, 6, 7 }, &cartridge);

    cartridge.write_u8(0x8002, 9);
    // The 2 KB bank 130 wraps around to bank 2.
    cartridge.write_u8(0x9FFF, 130);
    cartridge.write_u8(0xA000, 101);
    cartridge.write_u8(0xA001, 102);
    cartridge.write_u8(0xA002, 103);
    // The 1 KB bank 131 wraps around to bank 3.
    cartridge.write_u8(0xBFFF, 131);
    try expectChrBanks(.{ 18, 19, 4, 5, 101, 102, 103, 3 }, &cartridge);
}

test "bit 6 of the TC0690 register at $E000 selects the nametable mirroring" {
    var memory: Cartridge.Memory = .{};
    numberNametables(&memory);
    const rom = buildRomWithNumberedBanks(48, 2);
    var cartridge = try Cartridge.load(&rom, &memory);
    for ([_]u16{ 0xE000, 0xFFFC }, [_]u8{ 0x40, 0xBF }, [_][4]u8{ .{ 1, 1, 2, 2 }, .{ 1, 2, 1, 2 } }) |address, value, nametables| {
        cartridge.write_u8(address, value);
        try expectNametables(nametables, &cartridge);
    }
}

test "$C001 makes the TC0690 counter start again from the value at $C000" {
    var memory: Cartridge.Memory = .{};
    const rom = buildRomWithNumberedBanks(48, 2);
    var cartridge = try Cartridge.load(&rom, &memory);
    cartridge.write_u8(0xC002, 0);
    cartridge.write_u8(0xC000, 256 - 100);
    cartridge.clockScanlineCounter(0);
    try std.testing.expectEqual(null, cartridge.cyclesUntilIrq());

    cartridge.write_u8(0xC000, 256 - 2);
    cartridge.write_u8(0xC001, 0);
    cartridge.clockScanlineCounter(0);
    try std.testing.expectEqual(null, cartridge.cyclesUntilIrq());
    cartridge.clockScanlineCounter(0);
    try std.testing.expect(cartridge.cyclesUntilIrq() != null);
}

test "VRC6a switches 16 KB of PRG-ROM at $8000 and 8 KB at $C000 and keeps the last 8 KB at $E000" {
    var memory: Cartridge.Memory = .{};
    const rom = buildRomWithNumberedBanks(24, 8);
    var cartridge = try Cartridge.load(&rom, &memory);

    // The bits 2 to 11 of an address are ignored.
    cartridge.write_u8(0x8FFF, 3);
    cartridge.write_u8(0xC000, 13);
    try expectPrgRomBanks(.{ 6, 7, 13, 15 }, &cartridge);
    // The 16 KB bank 13 wraps around to bank 5, and the 8 KB bank 18 to bank 2.
    cartridge.write_u8(0x8000, 13);
    cartridge.write_u8(0xCFFF, 18);
    try expectPrgRomBanks(.{ 10, 11, 2, 15 }, &cartridge);
}

test "VRC6a switches eight 1 KB CHR banks" {
    var chr_rom: [16 * ppu_memory.chr_size]u8 = undefined;
    numberChrBanks(&chr_rom);
    var rom = buildRomWithNumberedBanks(24, 2) ++ chr_rom;
    rom[5] = 16;
    var memory: Cartridge.Memory = .{};
    var cartridge = try Cartridge.load(&rom, &memory);

    // Bank 131 wraps around to bank 3.
    const addresses = [_]u16{ 0xD000, 0xD001, 0xD002, 0xDFFF, 0xE000, 0xE001, 0xE002, 0xEFFF };
    for (addresses, [_]u8{ 101, 102, 103, 104, 105, 106, 107, 131 }) |address, bank| cartridge.write_u8(address, bank);
    try expectChrBanks(.{ 101, 102, 103, 104, 105, 106, 107, 3 }, &cartridge);
}

test "$B003 selects the nametable mirroring of VRC6a, and the sound registers do not change the mapping" {
    var memory: Cartridge.Memory = .{};
    numberNametables(&memory);
    const rom = buildRomWithNumberedBanks(24, 2);
    var cartridge = try Cartridge.load(&rom, &memory);
    const cases = [_]struct { value: u8, nametables: [4]u8 }{
        .{ .value = 0x20, .nametables = .{ 1, 2, 1, 2 } },
        .{ .value = 0x24, .nametables = .{ 1, 1, 2, 2 } },
        .{ .value = 0x28, .nametables = .{ 1, 1, 1, 1 } },
        .{ .value = 0x2C, .nametables = .{ 2, 2, 2, 2 } },
    };
    const sound_registers = [_]u16{ 0x9000, 0x9001, 0x9002, 0x9003, 0xA000, 0xA001, 0xA002, 0xB000, 0xB001, 0xB002 };
    for ([_]u8{ 0x00, 0x80 }) |ignored_bit| {
        for (cases) |case| {
            cartridge.write_u8(0xB003, case.value | ignored_bit);
            for (sound_registers) |address| cartridge.write_u8(address, 0x21);
            try expectNametables(case.nametables, &cartridge);
            try expectPrgRomBanks(.{ 0, 1, 0, 3 }, &cartridge);
        }
    }
}

/// Fills every 1 KB bank of `chr` with its own index.
fn numberChrBanks(chr: []u8) void {
    for (chr, 0..) |*byte, offset| byte.* = @intCast(offset / ppu_memory.chr_window_size);
}

/// `expected` holds the 1 KB banks from $0000 to $1FFF.
fn expectChrBanks(expected: [8]u8, cartridge: *const Cartridge) !void {
    for (expected, 0..) |bank, index| {
        try std.testing.expectEqual(bank, cartridge.ppu_memory.read(@intCast(index * ppu_memory.chr_window_size)));
    }
}

/// The first nametable of the VRAM starts with 1 and the second one with 2.
fn numberNametables(memory: *Cartridge.Memory) void {
    memory.vram[0] = 1;
    memory.vram[ppu_memory.vram_size / 2] = 2;
}

/// `expected` is the first byte of each nametable.
fn expectNametables(expected: [4]u8, cartridge: *const Cartridge) !void {
    for (expected, 0..) |first_byte, index| {
        try std.testing.expectEqual(first_byte, cartridge.ppu_memory.read(@intCast(0x2000 + index * 0x400)));
    }
}
