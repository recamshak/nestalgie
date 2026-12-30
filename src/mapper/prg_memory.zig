pub const prg_window_size = 8 * 1024;
pub const prg_windows_start = 0x6000;

/// Fills the window at $6000.
pub const PrgRam = [prg_window_size]u8;

pub const PrgWindow = *const [prg_window_size]u8;

/// Memory currently mapped at $6000, $8000, $A000, $C000 and $E000.
/// A mapper without memory at $6000 maps the bank at $E000 there.
pub const PrgWindows = [5]PrgWindow;

/// Banks past the end of `prg_rom` wrap around, because the hardware ignores the upper bank bits.
pub fn prgRomWindow(prg_rom: []const u8, bank: usize) PrgWindow {
    const bank_count = prg_rom.len / prg_window_size;
    return prg_rom[bank % bank_count * prg_window_size ..][0..prg_window_size];
}

/// Maps a 32 KB bank. A 16 KB ROM is mirrored, because its bank numbers wrap around.
pub fn prg32KbWindows(prg_rom: []const u8, bank: usize) PrgWindows {
    const first = bank * 4;
    const last = prgRomWindow(prg_rom, first + 3);
    return .{ last, prgRomWindow(prg_rom, first), prgRomWindow(prg_rom, first + 1), prgRomWindow(prg_rom, first + 2), last };
}
