//! https://www.nesdev.org/wiki/INES_Mapper_003
const PpuMemory = @import("ppu_memory.zig").PpuMemory;
const prg_memory = @import("prg_memory.zig");

/// Bus conflicts are not emulated.
pub const CNROM = struct {
    prg_rom: []const u8,
    /// 8 KB bank of CHR-ROM.
    selected_bank: u8 = 0,

    pub fn transferState(self: *CNROM, stream: anytype) !void {
        try stream.fields(self, .{.selected_bank});
    }

    pub fn prgWindows(self: *const CNROM) prg_memory.PrgWindows {
        return prg_memory.prg32KbWindows(self.prg_rom, 0);
    }

    pub fn write_u8(self: *CNROM, value: u8, ppu_memory: *PpuMemory) void {
        self.selected_bank = value;
        self.mapChrWindows(ppu_memory);
    }

    pub fn mapChrWindows(self: *const CNROM, ppu_memory: *PpuMemory) void {
        ppu_memory.mapChrBank(self.selected_bank);
    }
};
