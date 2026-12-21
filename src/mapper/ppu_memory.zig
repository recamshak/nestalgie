pub const chr_size = 8 * 1024;
pub const vram_size = 2 * 1024;

/// Pattern tables ($0000-$1FFF) backed by CHR-ROM or CHR-RAM, and nametables
/// ($2000-$2FFF) backed by the console VRAM.
pub const PpuMemory = struct {
    chr: []const u8,
    /// Aliases `chr` when the cartridge has CHR-RAM. Writes to CHR-ROM are ignored.
    chr_ram: ?*[chr_size]u8,
    vram: *[vram_size]u8,

    pub fn init(chr_rom: []const u8, chr_ram: *[chr_size]u8, vram: *[vram_size]u8) PpuMemory {
        const has_chr_ram = chr_rom.len == 0;
        return .{
            .chr = if (has_chr_ram) chr_ram else chr_rom,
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
