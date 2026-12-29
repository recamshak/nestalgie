//! https://www.nesdev.org/wiki/AxROM
const ppu_memory = @import("ppu_memory.zig");
const prg_memory = @import("prg_memory.zig");

const Register = packed struct(u8) {
    prg_bank: u4,
    nametable: u1,
    _pad: u3,
};

/// Bus conflicts are not emulated.
pub const AXROM = struct {
    pub const power_on_mirroring = singleScreen(0);

    prg_rom: []const u8,

    /// The hardware does not define the bank mapped at power-on.
    pub fn prgWindows(self: *const AXROM) prg_memory.PrgWindows {
        return prg_memory.prg32KbWindows(self.prg_rom, 0);
    }

    pub fn write_u8(self: *AXROM, value: u8, prg_windows: *prg_memory.PrgWindows, memory: *ppu_memory.PpuMemory) void {
        const register: Register = @bitCast(value);
        prg_windows.* = prg_memory.prg32KbWindows(self.prg_rom, register.prg_bank);
        memory.setMirroring(singleScreen(register.nametable));
    }

    fn singleScreen(nametable: u1) ppu_memory.Mirroring {
        return if (nametable == 0) .first_nametable_only else .second_nametable_only;
    }
};
