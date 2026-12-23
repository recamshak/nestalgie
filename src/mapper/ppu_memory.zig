pub const chr_size = 8 * 1024;
pub const vram_size = 2 * 1024;
const pattern_table_size = chr_size / 2;
const nametable_size = vram_size / 2;

/// Pattern tables ($0000-$1FFF) backed by CHR-ROM or CHR-RAM, and nametables
/// ($2000-$2FFF) backed by the console VRAM.
pub const PpuMemory = struct {
    chr: *const [chr_size]u8,
    /// Aliases `chr` when the cartridge has CHR-RAM. Writes to CHR-ROM are ignored.
    chr_ram: ?*[chr_size]u8,
    vram: *[vram_size]u8,

    pub fn init(chr_rom: []const u8, chr_ram: *[chr_size]u8, vram: *[vram_size]u8) PpuMemory {
        const has_chr_ram = chr_rom.len == 0;
        return .{
            .chr = if (has_chr_ram) chr_ram else chr_rom[0..chr_size],
            .chr_ram = if (has_chr_ram) chr_ram else null,
            .vram = vram,
        };
    }

    pub inline fn read(self: *const PpuMemory, address: u16) u8 {
        return switch (address & 0x2000) {
            0x0000 => self.chr[address & 0x1FFF],
            0x2000 => self.vram[address & 0x07FF],
            else => unreachable,
        };
    }

    pub inline fn patternTable(self: *const PpuMemory, index: u1) *const [pattern_table_size]u8 {
        return self.chr[@as(usize, index) * pattern_table_size ..][0..pattern_table_size];
    }

    /// Nametables 2 and 3 mirror 0 and 1, as in `read`.
    pub inline fn nametable(self: *const PpuMemory, index: u2) *const [nametable_size]u8 {
        return self.vram[@as(usize, index & 1) * nametable_size ..][0..nametable_size];
    }

    pub inline fn write(self: *PpuMemory, address: u16, value: u8) void {
        switch (address & 0x2000) {
            0x0000 => if (self.chr_ram) |chr_ram| {
                chr_ram[address & 0x1FFF] = value;
            },
            0x2000 => self.vram[address & 0x07FF] = value,
            else => unreachable,
        }
    }
};
