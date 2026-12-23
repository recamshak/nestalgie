pub const prg_window_size = 8 * 1024;
pub const prg_windows_start = 0x6000;

pub const PrgWindow = *const [prg_window_size]u8;

/// Memory currently mapped at $6000, $8000, $A000, $C000 and $E000.
/// A mapper without memory at $6000 maps the bank at $E000 there.
pub const PrgWindows = [5]PrgWindow;
