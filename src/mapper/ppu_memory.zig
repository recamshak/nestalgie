const std = @import("std");

pub const chr_size = 8 * 1024;
pub const vram_size = 2 * 1024;
pub const chr_window_size = 1024;
const nametable_size = vram_size / 2;

const ChrWindow = *const [chr_window_size]u8;
const Nametable = *[nametable_size]u8;

/// The values are part of the save format.
pub const Mirroring = enum(u2) { horizontal = 0, vertical = 1, first_nametable_only = 2, second_nametable_only = 3 };

/// Pattern tables ($0000-$1FFF) backed by CHR-ROM or CHR-RAM, and nametables
/// ($2000-$2FFF) backed by the console VRAM.
pub const PpuMemory = struct {
    chr: []const u8,
    /// Writes to CHR-ROM are ignored.
    chr_is_ram: bool,
    /// 1 KB of `chr` each, as currently mapped from $0000 to $1FFF.
    chr_windows: [chr_size / chr_window_size]ChrWindow,
    vram: *[vram_size]u8,
    nametables: [4]Nametable,

    pub fn init(chr_rom: []const u8, chr_ram: *[chr_size]u8, vram: *[vram_size]u8, mirroring: Mirroring) PpuMemory {
        const chr_is_ram = chr_rom.len == 0;
        var self: PpuMemory = .{
            .chr = if (chr_is_ram) chr_ram else chr_rom,
            .chr_is_ram = chr_is_ram,
            .chr_windows = undefined,
            .vram = vram,
            .nametables = undefined,
        };
        self.mapChrBank(0);
        self.setMirroring(mirroring);
        return self;
    }

    /// Maps an 8 KB bank to both pattern tables.
    pub fn mapChrBank(self: *PpuMemory, bank: usize) void {
        const first_window_bank = bank * self.chr_windows.len;
        for (0..self.chr_windows.len) |index| self.mapChrWindow(index, first_window_bank + index);
    }

    /// Banks past the end of `chr` wrap around, because the hardware ignores the upper bank bits.
    pub fn mapChrWindow(self: *PpuMemory, window_index: usize, bank: usize) void {
        const bank_count = self.chr.len / chr_window_size;
        self.chr_windows[window_index] = self.chr[bank % bank_count * chr_window_size ..][0..chr_window_size];
    }

    pub fn setMirroring(self: *PpuMemory, mirroring: Mirroring) void {
        self.nametables = self.nametablesFor(mirroring);
    }

    fn nametablesFor(self: *const PpuMemory, mirroring: Mirroring) [4]Nametable {
        const first = self.vram[0..nametable_size];
        const second = self.vram[nametable_size..];
        return switch (mirroring) {
            .horizontal => .{ first, first, second, second },
            .vertical => .{ first, second, first, second },
            .first_nametable_only => @splat(first),
            .second_nametable_only => @splat(second),
        };
    }

    /// Derived from `nametables`, because the PPU never needs it.
    pub fn currentMirroring(self: *const PpuMemory) Mirroring {
        return for (std.enums.values(Mirroring)) |mirroring| {
            if (std.meta.eql(self.nametablesFor(mirroring), self.nametables)) break mirroring;
        } else unreachable;
    }

    /// Null when the cartridge has CHR-ROM.
    pub fn chrRam(self: *const PpuMemory) ?*[chr_size]u8 {
        // `chr` is only const because it can be CHR-ROM.
        return if (self.chr_is_ram) @constCast(self.chr[0..chr_size]) else null;
    }

    pub inline fn read(self: *const PpuMemory, address: u16) u8 {
        return switch (address & 0x2000) {
            0x0000 => self.chrWindow(address)[address % chr_window_size],
            0x2000 => self.nametable(@truncate(address / nametable_size))[address % nametable_size],
            else => unreachable,
        };
    }

    inline fn chrWindow(self: *const PpuMemory, address: u16) ChrWindow {
        return self.chr_windows[address % chr_size / chr_window_size];
    }

    pub inline fn patternTableWindows(self: *const PpuMemory, index: u1) *const [4]ChrWindow {
        return self.chr_windows[@as(usize, index) * 4 ..][0..4];
    }

    pub inline fn nametable(self: *const PpuMemory, index: u2) Nametable {
        return self.nametables[index];
    }

    pub inline fn write(self: *PpuMemory, address: u16, value: u8) void {
        switch (address & 0x2000) {
            // `chr` is only const because it can be CHR-ROM.
            0x0000 => if (self.chr_is_ram) {
                @constCast(self.chrWindow(address))[address % chr_window_size] = value;
            },
            0x2000 => self.nametable(@truncate(address / nametable_size))[address % nametable_size] = value,
            else => unreachable,
        }
    }
};
