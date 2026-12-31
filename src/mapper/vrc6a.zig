//! https://www.nesdev.org/wiki/VRC6
const std = @import("std");
const PpuMemory = @import("ppu_memory.zig").PpuMemory;
const prg_memory = @import("prg_memory.zig");
const PrgRam = prg_memory.PrgRam;
const PrgWindows = prg_memory.PrgWindows;
const prgRomWindow = prg_memory.prgRomWindow;
const VrcIrq = @import("vrc_irq.zig").VrcIrq;
const Vrc6Audio = @import("vrc6_audio.zig").Vrc6Audio;
const log = std.log.scoped(.vrc6);

pub const VRC6a = struct {
    prg_rom: []const u8,
    /// The write protection in bit 7 of $B003 is not emulated.
    prg_ram: *PrgRam,
    /// Bank at $8000.
    prg_16kb_bank: u4 = 0,
    /// Bank at $C000.
    prg_8kb_bank: u5 = 0,
    /// 1 KB banks.
    chr_banks: [8]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7 },
    irq_counter: VrcIrq = .{},
    audio: Vrc6Audio = .{},

    /// Leaves out the mirroring, because `PpuMemory.currentMirroring` holds it.
    pub fn transferState(self: *VRC6a, stream: anytype) !void {
        try stream.fields(self, .{ .prg_16kb_bank, .prg_8kb_bank, .chr_banks, .irq_counter, .audio });
    }

    pub fn prgWindows(self: *const VRC6a) PrgWindows {
        const first_8kb_bank = @as(usize, self.prg_16kb_bank) * 2;
        return .{
            self.prg_ram,
            prgRomWindow(self.prg_rom, first_8kb_bank),
            prgRomWindow(self.prg_rom, first_8kb_bank + 1),
            prgRomWindow(self.prg_rom, self.prg_8kb_bank),
            prgRomWindow(self.prg_rom, self.prg_rom.len / prg_memory.prg_window_size - 1),
        };
    }

    pub fn write_u8(self: *VRC6a, address: u16, value: u8, prg_windows: *PrgWindows, ppu_memory: *PpuMemory) void {
        const register = address & 0xF003;
        switch (register) {
            0x8000...0x8003 => {
                self.prg_16kb_bank = @truncate(value);
                prg_windows.* = self.prgWindows();
            },
            0x9000...0x9003, 0xA000...0xA002, 0xB000...0xB002 => self.audio.writeRegister(register, value),
            0xB003 => writeBankingMode(value, ppu_memory),
            0xC000...0xC003 => {
                self.prg_8kb_bank = @truncate(value);
                prg_windows.* = self.prgWindows();
            },
            0xD000...0xD003 => self.switchChrBank(register - 0xD000, value, ppu_memory),
            0xE000...0xE003 => self.switchChrBank(register - 0xE000 + 4, value, ppu_memory),
            0xF000 => self.irq_counter.reload_value = value,
            0xF001 => self.irq_counter.writeControl(value),
            0xF002 => self.irq_counter.acknowledge(),
            else => {},
        }
    }

    /// Only supports the modes with 1 KB CHR banks and a standard mirroring.
    fn writeBankingMode(value: u8, ppu_memory: *PpuMemory) void {
        ppu_memory.setMirroring(switch (value & 0x7F) {
            0x20 => .vertical,
            0x24 => .horizontal,
            0x28 => .first_nametable_only,
            0x2C => .second_nametable_only,
            else => return log.warn("unsupported $B003 mode ${X:02}", .{value}),
        });
    }

    fn switchChrBank(self: *VRC6a, window_index: usize, bank: u8, ppu_memory: *PpuMemory) void {
        self.chr_banks[window_index] = bank;
        ppu_memory.mapChrWindow(window_index, bank);
    }

    pub fn irq(self: *const VRC6a) bool {
        return self.irq_counter.irq;
    }

    pub fn mapChrWindows(self: *const VRC6a, ppu_memory: *PpuMemory) void {
        for (self.chr_banks, 0..) |bank, index| ppu_memory.mapChrWindow(index, bank);
    }
};
