//! https://www.nesdev.org/wiki/MMC3
const std = @import("std");
const PpuMemory = @import("ppu_memory.zig").PpuMemory;
const prg_memory = @import("prg_memory.zig");
const PrgWindows = prg_memory.PrgWindows;
const prgRomWindow = prg_memory.prgRomWindow;

pub const PrgRam = [prg_memory.prg_window_size]u8;

const BankSelect = packed struct(u8) {
    register: u3 = 0,
    _pad: u3 = 0,
    prg_mode: enum(u1) { switchable_8000, switchable_c000 } = .switchable_8000,
    swap_pattern_tables: bool = false,
};

pub const MMC3 = struct {
    prg_rom: []const u8,
    /// The write protection of $A001 is not emulated.
    prg_ram: *PrgRam,
    bank_select: BankSelect = .{},
    /// R0 to R5 select CHR banks, R6 and R7 select PRG banks.
    bank_registers: [8]u8 = .{ 0, 2, 4, 5, 6, 7, 0, 1 },
    scanline_counter: ScanlineCounter = .{},

    pub fn transferState(self: *MMC3, stream: anytype) !void {
        try stream.values(.{ &self.bank_select, &self.bank_registers, &self.scanline_counter });
    }

    pub fn prgWindows(self: *const MMC3) PrgWindows {
        const bank_count = self.prg_rom.len / prg_memory.prg_window_size;
        const switchable = prgRomWindow(self.prg_rom, self.bank_registers[6]);
        const second_to_last = prgRomWindow(self.prg_rom, bank_count - 2);
        const at_8000, const at_c000 = switch (self.bank_select.prg_mode) {
            .switchable_8000 => .{ switchable, second_to_last },
            .switchable_c000 => .{ second_to_last, switchable },
        };
        return .{
            self.prg_ram,
            at_8000,
            prgRomWindow(self.prg_rom, self.bank_registers[7]),
            at_c000,
            prgRomWindow(self.prg_rom, bank_count - 1),
        };
    }

    pub fn write_u8(self: *MMC3, address: u16, value: u8, prg_windows: *PrgWindows, ppu_memory: *PpuMemory) void {
        switch (address & 0xE001) {
            0x8000 => {
                self.bank_select = @bitCast(value);
                self.mapBanks(prg_windows, ppu_memory);
            },
            0x8001 => {
                self.bank_registers[self.bank_select.register] = value;
                self.mapBanks(prg_windows, ppu_memory);
            },
            0xA000 => ppu_memory.setMirroring(if (value & 1 == 0) .vertical else .horizontal),
            0xC000 => self.scanline_counter.reload_value = value,
            0xC001 => self.scanline_counter.reload_requested = true,
            0xE000 => self.scanline_counter.disableIrq(),
            0xE001 => self.scanline_counter.irq_enabled = true,
            else => {},
        }
    }

    pub fn writePrgRam(self: *MMC3, address: u16, value: u8) void {
        self.prg_ram[address % self.prg_ram.len] = value;
    }

    fn mapBanks(self: *const MMC3, prg_windows: *PrgWindows, ppu_memory: *PpuMemory) void {
        prg_windows.* = self.prgWindows();
        self.mapChrWindows(ppu_memory);
    }

    pub fn mapChrWindows(self: *const MMC3, ppu_memory: *PpuMemory) void {
        const r = &self.bank_registers;
        const banks = [8]u8{ r[0] & 0xFE, r[0] | 1, r[1] & 0xFE, r[1] | 1, r[2], r[3], r[4], r[5] };
        const swapped_index_bit: usize = if (self.bank_select.swap_pattern_tables) 4 else 0;
        for (banks, 0..) |bank, index| ppu_memory.mapChrWindow(index ^ swapped_index_bit, bank);
    }

    pub fn clockScanlineCounter(self: *MMC3) void {
        self.scanline_counter.clock();
    }

    pub fn irq(self: *const MMC3) bool {
        return self.scanline_counter.irq;
    }
};

const ScanlineCounter = struct {
    value: u8 = 0,
    reload_value: u8 = 0,
    reload_requested: bool = false,
    irq_enabled: bool = false,
    irq: bool = false,

    pub fn transferState(self: *ScanlineCounter, stream: anytype) !void {
        try stream.values(.{ &self.value, &self.reload_value, &self.reload_requested, &self.irq_enabled, &self.irq });
    }

    fn disableIrq(self: *ScanlineCounter) void {
        self.irq_enabled = false;
        self.irq = false;
    }

    fn clock(self: *ScanlineCounter) void {
        if (self.value == 0 or self.reload_requested) {
            self.value = self.reload_value;
            self.reload_requested = false;
        } else {
            self.value -= 1;
        }
        if (self.value == 0 and self.irq_enabled) self.irq = true;
    }
};

const kilobyte = 1024;
const test_chr_bank_count = 32;

/// Every 1 KB CHR bank starts with its own index.
const TestMmc3 = struct {
    prg_rom: [32 * kilobyte]u8 = @splat(0),
    chr_rom: [test_chr_bank_count * kilobyte]u8 = @splat(0),
    chr_ram: [8 * kilobyte]u8 = @splat(0),
    vram: [2 * kilobyte]u8 = @splat(0),
    prg_ram: PrgRam = @splat(0),
    mmc3: MMC3 = undefined,
    prg_windows: PrgWindows = undefined,
    ppu_memory: PpuMemory = undefined,

    fn init(self: *TestMmc3) void {
        self.* = .{};
        for (0..test_chr_bank_count) |bank| self.chr_rom[bank * kilobyte] = @intCast(bank);
        self.mmc3 = .{ .prg_rom = &self.prg_rom, .prg_ram = &self.prg_ram };
        self.prg_windows = self.mmc3.prgWindows();
        self.ppu_memory = .init(&self.chr_rom, &self.chr_ram, &self.vram, .vertical);
    }

    fn write(self: *TestMmc3, address: u16, value: u8) void {
        self.mmc3.write_u8(address, value, &self.prg_windows, &self.ppu_memory);
    }

    fn selectBanks(self: *TestMmc3, mode: u8, banks: [8]u8) void {
        for (banks, 0..) |bank, register| {
            self.write(0x8000, mode | @as(u8, @intCast(register)));
            self.write(0x8001, bank);
        }
    }

    fn expectChrBanks(self: *TestMmc3, expected: [8]u8) !void {
        for (expected, self.ppu_memory.chr_windows) |bank, window| try std.testing.expectEqual(bank, window[0]);
    }
};

test "bit 7 of the bank select swaps the 2 KB and 1 KB CHR banks" {
    var system: TestMmc3 = undefined;
    system.init();

    // The low bit of a 2 KB bank number is ignored, and bank 33 wraps around to bank 1.
    system.selectBanks(0x00, .{ 9, 12, 20, 21, 22, 33, 0, 0 });
    try system.expectChrBanks(.{ 8, 9, 12, 13, 20, 21, 22, 1 });
    system.write(0x8000, 0x80);
    try system.expectChrBanks(.{ 20, 21, 22, 1, 8, 9, 12, 13 });
}

test "$A000 selects the nametable mirroring" {
    var system: TestMmc3 = undefined;
    system.init();
    system.vram[0] = 1;
    system.vram[kilobyte] = 2;
    const cases = [_]struct { value: u8, nametables: [4]u8 }{
        .{ .value = 0, .nametables = .{ 1, 2, 1, 2 } },
        .{ .value = 1, .nametables = .{ 1, 1, 2, 2 } },
    };

    for (cases) |case| {
        system.write(0xA000, case.value);
        for (case.nametables, system.ppu_memory.nametables) |expected, nametable| {
            try std.testing.expectEqual(expected, nametable[0]);
        }
    }
}

fn clocksUntilIrq(mmc3: *MMC3) usize {
    var clocks: usize = 0;
    while (!mmc3.irq()) : (clocks += 1) mmc3.clockScanlineCounter();
    return clocks;
}

test "the scanline counter raises its IRQ one clock after counting down the reload value" {
    var system: TestMmc3 = undefined;
    system.init();
    system.write(0xC000, 20);
    system.write(0xC001, 0);
    system.write(0xE001, 0);
    try std.testing.expectEqual(21, clocksUntilIrq(&system.mmc3));

    system.write(0xE000, 0);
    try std.testing.expect(!system.mmc3.irq());
    for (0..100) |_| system.mmc3.clockScanlineCounter();
    try std.testing.expect(!system.mmc3.irq());
}
