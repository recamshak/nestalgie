const prg_memory = @import("prg_memory.zig");
const PrgWindows = prg_memory.PrgWindows;
const prgRomWindow = prg_memory.prgRomWindow;

pub const NROM = struct {
    prg_rom: []const u8,

    /// A 16 KB ROM is mirrored, because its bank numbers wrap around.
    pub fn prgWindows(self: *const NROM) PrgWindows {
        const last = prgRomWindow(self.prg_rom, 3);
        return .{ last, prgRomWindow(self.prg_rom, 0), prgRomWindow(self.prg_rom, 1), prgRomWindow(self.prg_rom, 2), last };
    }
};
