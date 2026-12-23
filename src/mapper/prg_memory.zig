pub const prg_window_size = 8 * 1024;

/// 8 KB of PRG-ROM each, as currently mapped at $8000, $A000, $C000 and $E000.
pub const PrgWindows = [4]*const [prg_window_size]u8;
