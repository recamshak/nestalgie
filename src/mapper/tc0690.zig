//! https://www.nesdev.org/wiki/INES_Mapper_048
const PpuMemory = @import("ppu_memory.zig").PpuMemory;
const prg_memory = @import("prg_memory.zig");
const PrgWindows = prg_memory.PrgWindows;
const prgRomWindow = prg_memory.prgRomWindow;
const ScanlineCounter = @import("scanline_counter.zig").ScanlineCounter;

/// CPU cycles by which the IRQ comes later than on MMC3. The NESdev wiki gives about 4, and Mesen uses 22. The IRQ handler
/// of Bubble Bobble 2 changes the scroll position close to the end of a scanline. With every tested delay below 10 cycles,
/// a screen split flickers in at least one round. Every tested delay from 10 to 24 cycles gives the same stable picture.
const irq_delay_cycles = 22;

pub const TC0690 = struct {
    prg_rom: []const u8,
    /// 8 KB banks at $8000 and $A000.
    prg_banks: [2]u6 = .{ 0, 1 },
    /// 2 KB banks at $0000 and $0800.
    chr_2kb_banks: [2]u8 = .{ 0, 1 },
    /// 1 KB banks at $1000, $1400, $1800 and $1C00.
    chr_1kb_banks: [4]u8 = .{ 4, 5, 6, 7 },
    scanline_counter: ScanlineCounter = .{},
    /// CPU cycles during which `irq` still hides the IRQ of the scanline counter. Always 0 without such an IRQ, and at the
    /// end of a scanline, so a save leaves it out.
    remaining_irq_delay_cycles: u32 = 0,

    /// Leaves out the mirroring, because `PpuMemory.currentMirroring` holds it.
    pub fn transferState(self: *TC0690, stream: anytype) !void {
        try stream.fields(self, .{ .prg_banks, .chr_2kb_banks, .chr_1kb_banks, .scanline_counter });
    }

    pub fn prgWindows(self: *const TC0690) PrgWindows {
        const bank_count = self.prg_rom.len / prg_memory.prg_window_size;
        const last = prgRomWindow(self.prg_rom, bank_count - 1);
        return .{
            last,
            prgRomWindow(self.prg_rom, self.prg_banks[0]),
            prgRomWindow(self.prg_rom, self.prg_banks[1]),
            prgRomWindow(self.prg_rom, bank_count - 2),
            last,
        };
    }

    pub fn write_u8(self: *TC0690, address: u16, value: u8, prg_windows: *PrgWindows, ppu_memory: *PpuMemory) void {
        const register = address & 0xE003;
        switch (register) {
            0x8000, 0x8001 => {
                self.prg_banks[register - 0x8000] = @truncate(value);
                prg_windows.* = self.prgWindows();
            },
            0x8002, 0x8003 => {
                self.chr_2kb_banks[register - 0x8002] = value;
                self.mapChrWindows(ppu_memory);
            },
            0xA000...0xA003 => {
                self.chr_1kb_banks[register - 0xA000] = value;
                self.mapChrWindows(ppu_memory);
            },
            // The game writes the value for a counter that counts up, and `ScanlineCounter` counts down.
            0xC000 => self.scanline_counter.reload_value = ~value,
            0xC001 => self.scanline_counter.reload_requested = true,
            0xC002 => self.scanline_counter.irq_enabled = true,
            0xC003 => {
                self.scanline_counter.disableIrq();
                self.remaining_irq_delay_cycles = 0;
            },
            0xE000 => ppu_memory.setMirroring(if (value & 0x40 == 0) .vertical else .horizontal),
            else => {},
        }
    }

    pub fn mapChrWindows(self: *const TC0690, ppu_memory: *PpuMemory) void {
        for (self.chr_2kb_banks, 0..) |bank, index| {
            const first_1kb_bank = @as(usize, bank) * 2;
            ppu_memory.mapChrWindow(index * 2, first_1kb_bank);
            ppu_memory.mapChrWindow(index * 2 + 1, first_1kb_bank + 1);
        }
        for (self.chr_1kb_banks, 4..) |bank, index| ppu_memory.mapChrWindow(index, bank);
    }

    /// See `Cartridge.clockScanlineCounter`.
    pub fn clockScanlineCounter(self: *TC0690, elapsed_cycles: u32) void {
        const had_irq = self.scanline_counter.irq;
        self.scanline_counter.clock();
        if (self.scanline_counter.irq and !had_irq) self.remaining_irq_delay_cycles = irq_delay_cycles -| elapsed_cycles;
    }

    pub fn runCpuCycles(self: *TC0690, cycles: u32) void {
        self.remaining_irq_delay_cycles -|= cycles;
    }

    /// See `Cartridge.cyclesUntilIrq`.
    pub fn cyclesUntilIrq(self: *const TC0690) ?u32 {
        return if (self.remaining_irq_delay_cycles > 0) self.remaining_irq_delay_cycles else null;
    }

    pub fn irq(self: *const TC0690) bool {
        return self.scanline_counter.irq and self.remaining_irq_delay_cycles == 0;
    }
};
