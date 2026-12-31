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
    /// 32 KB bank. The hardware does not define the one mapped at power-on.
    selected_bank: u4 = 0,

    /// Leaves out the nametable, because `PpuMemory.currentMirroring` holds it.
    pub fn transferState(self: *AXROM, stream: anytype) !void {
        try stream.fields(self, .{.selected_bank});
    }

    pub fn prgWindows(self: *const AXROM) prg_memory.PrgWindows {
        return prg_memory.prg32KbWindows(self.prg_rom, self.selected_bank);
    }

    pub fn write_u8(self: *AXROM, value: u8, prg_windows: *prg_memory.PrgWindows, memory: *ppu_memory.PpuMemory) void {
        const register: Register = @bitCast(value);
        self.selected_bank = register.prg_bank;
        prg_windows.* = self.prgWindows();
        memory.setMirroring(singleScreen(register.nametable));
    }

    fn singleScreen(nametable: u1) ppu_memory.Mirroring {
        return if (nametable == 0) .first_nametable_only else .second_nametable_only;
    }
};
