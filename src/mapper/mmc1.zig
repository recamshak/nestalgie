//! https://www.nesdev.org/wiki/MMC1
const ppu_memory = @import("ppu_memory.zig");
const PpuMemory = ppu_memory.PpuMemory;
const prg_memory = @import("prg_memory.zig");
const PrgRam = prg_memory.PrgRam;
const PrgWindows = prg_memory.PrgWindows;
const prgRomWindow = prg_memory.prgRomWindow;

const PrgMode = enum(u2) {
    switchable_32kb = 0,
    switchable_32kb_alias = 1,
    /// The first 16 KB bank is fixed at $8000.
    switchable_c000 = 2,
    /// The last 16 KB bank is fixed at $C000.
    switchable_8000 = 3,
};

const ChrMode = enum(u1) { switchable_8kb = 0, switchable_4kb = 1 };

const Control = packed struct(u5) {
    mirroring: enum(u2) { first_nametable_only = 0, second_nametable_only = 1, vertical = 2, horizontal = 3 },
    prg_mode: PrgMode,
    chr_mode: ChrMode,
};

/// A program loads a register with five writes of one bit, lowest bit first.
///
/// The hardware ignores the second of two writes on consecutive CPU cycles. This is not emulated, because the CPU only
/// writes the final value of a read-modify-write instruction.
///
/// Boards with 512 KB of PRG-ROM or more than 8 KB of PRG-RAM are not supported. They use bits of the CHR bank registers
/// to select the additional banks.
pub const MMC1 = struct {
    /// The bit set here reaches bit 0 after four writes, which marks the fifth one.
    pub const empty_shift_register = 0b10000;

    prg_rom: []const u8,
    /// The write protection in bit 4 of the PRG bank register is not emulated.
    prg_ram: *PrgRam,
    shift_register: u5 = empty_shift_register,
    prg_mode: PrgMode = .switchable_8000,
    chr_mode: ChrMode = .switchable_8kb,
    /// 4 KB banks at $0000 and $1000. The first one selects both in 8 KB mode.
    chr_banks: [2]u5 = .{ 0, 0 },
    /// 16 KB bank.
    prg_bank: u4 = 0,

    /// Leaves out the mirroring, because `PpuMemory.currentMirroring` holds it.
    pub fn transferState(self: *MMC1, stream: anytype) !void {
        try stream.values(.{ &self.shift_register, &self.prg_mode, &self.chr_mode, &self.chr_banks, &self.prg_bank });
        // Without a set bit, the fifth write would not be recognized.
        try stream.require(self.shift_register != 0);
    }

    pub fn prgWindows(self: *const MMC1) PrgWindows {
        const last_bank = self.prg_rom.len / (2 * prg_memory.prg_window_size) - 1;
        const at_8000: usize, const at_c000: usize = switch (self.prg_mode) {
            .switchable_32kb, .switchable_32kb_alias => .{ self.prg_bank & 0xE, self.prg_bank | 1 },
            .switchable_c000 => .{ 0, self.prg_bank },
            .switchable_8000 => .{ self.prg_bank, last_bank },
        };
        return .{
            self.prg_ram,
            prgRomWindow(self.prg_rom, 2 * at_8000),
            prgRomWindow(self.prg_rom, 2 * at_8000 + 1),
            prgRomWindow(self.prg_rom, 2 * at_c000),
            prgRomWindow(self.prg_rom, 2 * at_c000 + 1),
        };
    }

    pub fn write_u8(self: *MMC1, address: u16, value: u8, prg_windows: *PrgWindows, memory: *PpuMemory) void {
        if (value & 0x80 != 0) {
            self.shift_register = empty_shift_register;
            self.prg_mode = .switchable_8000;
            prg_windows.* = self.prgWindows();
            return;
        }
        const is_fifth_write = self.shift_register & 1 == 1;
        const shifted = @as(u5, @intCast(value & 1)) << 4 | self.shift_register >> 1;
        if (is_fifth_write) {
            self.shift_register = empty_shift_register;
            self.loadRegister(address, shifted, prg_windows, memory);
        } else {
            self.shift_register = shifted;
        }
    }

    fn loadRegister(self: *MMC1, address: u16, value: u5, prg_windows: *PrgWindows, memory: *PpuMemory) void {
        switch (address & 0xE000) {
            0x8000 => {
                const control: Control = @bitCast(value);
                self.prg_mode = control.prg_mode;
                self.chr_mode = control.chr_mode;
                prg_windows.* = self.prgWindows();
                self.mapChrWindows(memory);
                memory.setMirroring(switch (control.mirroring) {
                    inline else => |mirroring| @field(ppu_memory.Mirroring, @tagName(mirroring)),
                });
            },
            0xA000 => {
                self.chr_banks[0] = value;
                self.mapChrWindows(memory);
            },
            0xC000 => {
                self.chr_banks[1] = value;
                self.mapChrWindows(memory);
            },
            0xE000 => {
                self.prg_bank = @truncate(value);
                prg_windows.* = self.prgWindows();
            },
            else => unreachable,
        }
    }

    pub fn mapChrWindows(self: *const MMC1, memory: *PpuMemory) void {
        const banks: [2]u5 = switch (self.chr_mode) {
            .switchable_8kb => .{ self.chr_banks[0] & 0x1E, self.chr_banks[0] | 1 },
            .switchable_4kb => self.chr_banks,
        };
        for (0..8) |index| memory.mapChrWindow(index, @as(usize, banks[index / 4]) * 4 + index % 4);
    }
};
