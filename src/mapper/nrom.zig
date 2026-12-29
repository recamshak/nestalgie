const prg_memory = @import("prg_memory.zig");

pub const NROM = struct {
    prg_rom: []const u8,

    pub fn prgWindows(self: *const NROM) prg_memory.PrgWindows {
        return prg_memory.prgBankWindows(self.prg_rom, 0);
    }
};
