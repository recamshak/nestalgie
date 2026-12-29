//! https://www.nesdev.org/wiki/INES_Mapper_003
const PpuMemory = @import("ppu_memory.zig").PpuMemory;
const prg_memory = @import("prg_memory.zig");

/// Bus conflicts are not emulated.
pub const CNROM = struct {
    prg_rom: []const u8,

    pub fn prgWindows(self: *const CNROM) prg_memory.PrgWindows {
        return prg_memory.prg32KbWindows(self.prg_rom, 0);
    }

    pub fn write_u8(_: *CNROM, value: u8, ppu_memory: *PpuMemory) void {
        ppu_memory.mapChrBank(value);
    }
};
