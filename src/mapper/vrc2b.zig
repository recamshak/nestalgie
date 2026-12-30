//! https://www.nesdev.org/wiki/VRC2_and_VRC4
const PpuMemory = @import("ppu_memory.zig").PpuMemory;
const prg_memory = @import("prg_memory.zig");
const PrgRam = prg_memory.PrgRam;
const PrgWindows = prg_memory.PrgWindows;
const prgRomWindow = prg_memory.prgRomWindow;

/// The VRC4 boards with the same iNES mapper number are not supported.
pub const VRC2b = struct {
    prg_rom: []const u8,
    /// Stands in for the one bit that the VRC2 stores at $6000. Contra locks up if it cannot read that bit back.
    prg_ram: *PrgRam,
    /// 8 KB banks at $8000 and $A000.
    prg_banks: [2]u5 = .{ 0, 1 },
    /// 1 KB banks.
    chr_banks: [8]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7 },

    /// Leaves out the mirroring, because `PpuMemory.currentMirroring` holds it.
    pub fn transferState(self: *VRC2b, stream: anytype) !void {
        try stream.values(.{ &self.prg_banks, &self.chr_banks });
    }

    pub fn prgWindows(self: *const VRC2b) PrgWindows {
        const bank_count = self.prg_rom.len / prg_memory.prg_window_size;
        return .{
            self.prg_ram,
            prgRomWindow(self.prg_rom, self.prg_banks[0]),
            prgRomWindow(self.prg_rom, self.prg_banks[1]),
            prgRomWindow(self.prg_rom, bank_count - 2),
            prgRomWindow(self.prg_rom, bank_count - 1),
        };
    }

    pub fn write_u8(self: *VRC2b, address: u16, value: u8, prg_windows: *PrgWindows, ppu_memory: *PpuMemory) void {
        switch (address & 0xF000) {
            0x8000 => {
                self.prg_banks[0] = @truncate(value);
                prg_windows.* = self.prgWindows();
            },
            0x9000 => ppu_memory.setMirroring(if (value & 1 == 0) .vertical else .horizontal),
            0xA000 => {
                self.prg_banks[1] = @truncate(value);
                prg_windows.* = self.prgWindows();
            },
            0xB000...0xE000 => {
                const window_index = (address / 0x1000 - 0xB) * 2 + (address >> 1 & 1);
                const bank = &self.chr_banks[window_index];
                const half = value & 0x0F;
                bank.* = if (address & 1 == 0) (bank.* & 0xF0) | half else half << 4 | (bank.* & 0x0F);
                ppu_memory.mapChrWindow(window_index, bank.*);
            },
            else => {},
        }
    }

    pub fn mapChrWindows(self: *const VRC2b, ppu_memory: *PpuMemory) void {
        for (self.chr_banks, 0..) |bank, index| ppu_memory.mapChrWindow(index, bank);
    }
};
