const std = @import("std");
const Mirroring = @import("mapper/ppu_memory.zig").Mirroring;
const log = std.log.scoped(.ines);
const TvSystem = enum(u1) {
    NTSC = 0,
    PAL = 1,
};
const TvSystemExt = enum(u2) {
    NTSC = 0,
    PAL = 1,
    DUAL = 2,
};

const Flags6 = packed struct(u8) {
    nametable_arrangement: u1,
    persistent_memory: u1,
    trainer: u1,
    alternative_nametable_layout: u1,
    mapper_number_lo: u4,
};

const Flags7 = packed struct(u8) {
    vs_unisystem: u1,
    play_choice: u1,
    nes2_format: u2,
    mapper_number_hi: u4,
};

const Flags9 = packed struct(u8) {
    tv_system: u1,
    reserverd: u7,
};
const Flags10 = packed struct(u8) {
    tv_system: u2,
    _pad1: u2,
    prg_ram: u1,
    bus_conflicts: u1,
    _pad2: u2,
};

const Header = packed struct(u128) {
    magic_number: u32,
    prg_rom_size: u8,
    chr_rom_size: u8,
    flags6: Flags6,
    flags7: Flags7,
    prg_ram_size: u8,
    flags9: Flags9,
    flags10: Flags10,
    unused1: u8,
    unused2: u8,
    unused3: u8,
    unused4: u8,
    unused5: u8,
};

const magic_number = "NES\x1A";

pub const ParseError = error{ MissingMagicNumber, UnsupportedTrainer, TruncatedRom, MissingPrgRom };

pub const INes = struct {
    /// Never empty. Its length is a multiple of 16 KB.
    prg_rom: []const u8,
    /// Empty when the cartridge has CHR-RAM. Its length is a multiple of 8 KB.
    chr_rom: []const u8,
    mapper_number: u8,
    mirroring: Mirroring,
};

/// The result points into `bytes`.
pub fn parse(bytes: []const u8) ParseError!INes {
    if (!std.mem.startsWith(u8, bytes, magic_number)) return ParseError.MissingMagicNumber;
    if (bytes.len < @sizeOf(Header)) return ParseError.TruncatedRom;
    const header = std.mem.bytesAsValue(Header, bytes[0..@sizeOf(Header)]).*;
    const mapper_number = @as(u8, header.flags7.mapper_number_hi) << 4 | header.flags6.mapper_number_lo;
    log.info("mapper {d}, {d} x 16 KB PRG-ROM, {d} x 8 KB CHR-ROM", .{ mapper_number, header.prg_rom_size, header.chr_rom_size });
    // Skipping the trainer would hide failures in games that need it.
    if (header.flags6.trainer == 1) return ParseError.UnsupportedTrainer;
    if (header.prg_rom_size == 0) return ParseError.MissingPrgRom;
    const prg_rom_start = @sizeOf(Header);
    const prg_rom_end = prg_rom_start + 16384 * @as(u32, header.prg_rom_size);
    const chr_rom_start = prg_rom_end;
    const chr_rom_end = chr_rom_start + 8192 * @as(u32, header.chr_rom_size);
    if (bytes.len < chr_rom_end) return ParseError.TruncatedRom;

    return .{
        .prg_rom = bytes[prg_rom_start..prg_rom_end],
        .chr_rom = bytes[chr_rom_start..chr_rom_end],
        .mapper_number = mapper_number,
        .mirroring = if (header.flags6.nametable_arrangement == 1) .vertical else .horizontal,
    };
}

const test_prg_rom_len = 2 * 16 * 1024;
const test_chr_rom_len = 8 * 1024;

/// Mapper 0x42 with vertical mirroring. PRG-ROM is filled with 1 and CHR-ROM with 2.
fn buildImage() [16 + test_prg_rom_len + test_chr_rom_len]u8 {
    const padding: [8]u8 = @splat(0);
    const prg_rom: [test_prg_rom_len]u8 = @splat(1);
    const chr_rom: [test_chr_rom_len]u8 = @splat(2);
    return "NES\x1A".* ++ [_]u8{ 2, 1, 0x21, 0x40 } ++ padding ++ prg_rom ++ chr_rom;
}

test "a valid image is split into PRG-ROM, CHR-ROM, mapper number and mirroring" {
    const image = buildImage();
    const ines = try parse(&image);
    try std.testing.expectEqualSlices(u8, &@as([test_prg_rom_len]u8, @splat(1)), ines.prg_rom);
    try std.testing.expectEqualSlices(u8, &@as([test_chr_rom_len]u8, @splat(2)), ines.chr_rom);
    try std.testing.expectEqual(0x42, ines.mapper_number);
    try std.testing.expectEqual(.vertical, ines.mirroring);
}

test "an image without the magic number is rejected" {
    var image = buildImage();
    image[3] = 0;
    try std.testing.expectError(error.MissingMagicNumber, parse(&image));
}

test "an image with a trainer is rejected" {
    var image = buildImage();
    image[6] |= 0x04;
    try std.testing.expectError(error.UnsupportedTrainer, parse(&image));
}

test "an image without PRG-ROM is rejected" {
    var image = buildImage();
    image[4] = 0;
    try std.testing.expectError(error.MissingPrgRom, parse(&image));
}

test "an image shorter than its header or than the header declares is rejected" {
    const image = buildImage();
    try std.testing.expectError(error.TruncatedRom, parse(image[0..15]));
    try std.testing.expectError(error.TruncatedRom, parse(image[0 .. image.len - 1]));
}
