const INes = @import("../ines.zig").INes;
const PpuMemory = @import("ppu_memory.zig").PpuMemory;

pub const NROM = struct {
    prg_rom: []const u8,
    address_mask: u16,
    ppu_memory: PpuMemory,

    pub inline fn read_u8(self: *NROM, address: u16) u8 {
        return self.prg_rom[address & self.address_mask];
    }

    pub inline fn write_u8(_: *NROM, _: u16, _: u8) void {}

    pub inline fn ppuMemory(self: *const NROM) *const PpuMemory {
        return &self.ppu_memory;
    }

    pub inline fn ppu_read(self: *NROM, address: u16) u8 {
        return self.ppu_memory.read(address);
    }

    pub inline fn ppu_write(self: *NROM, address: u16, value: u8) void {
        self.ppu_memory.write(address, value);
    }

    pub fn getPointer(self: *NROM, address: u16) [*]const u8 {
        return self.prg_rom[address & self.address_mask ..].ptr;
    }

    pub fn from_ines(ines: *const INes, ppu_memory: PpuMemory) NROM {
        return .{
            .prg_rom = ines.prg_rom,
            .address_mask = if (ines.header.prg_rom_size == 1) 0x3FFF else 0x7FFF,
            .ppu_memory = ppu_memory,
        };
    }
};
