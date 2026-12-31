const prg_memory = @import("prg_memory.zig");
const PrgWindows = prg_memory.PrgWindows;
const prgRomWindow = prg_memory.prgRomWindow;

pub const UXROM = struct {
    prg_rom: []const u8,
    /// 16 KB bank at $8000. The last one is fixed at $C000.
    selected_bank: u8 = 0,

    pub fn transferState(self: *UXROM, stream: anytype) !void {
        try stream.fields(self, .{.selected_bank});
    }

    pub fn prgWindows(self: *const UXROM) PrgWindows {
        const window_count = self.prg_rom.len / prg_memory.prg_window_size;
        const selected = @as(usize, self.selected_bank) * 2;
        const last = prgRomWindow(self.prg_rom, window_count - 1);
        return .{
            last,
            prgRomWindow(self.prg_rom, selected),
            prgRomWindow(self.prg_rom, selected + 1),
            prgRomWindow(self.prg_rom, window_count - 2),
            last,
        };
    }

    pub fn write_u8(self: *UXROM, value: u8, prg_windows: *PrgWindows) void {
        self.selected_bank = value;
        prg_windows.* = self.prgWindows();
    }
};
