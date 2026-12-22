const std = @import("std");
const nestalgie = @import("nestalgie");

/// NES colors in RGB565 with red in the high bits. The ST7789 receives them little endian.
pub const palette: [64]u16 = blk: {
    var colors: [64]u16 = undefined;
    for (&colors, nestalgie.Palette.colors) |*color, rgb| color.* = fromRgb(rgb);
    break :blk colors;
};

pub fn fromRgb(color: nestalgie.Palette.Rgb) u16 {
    return @as(u16, color.r >> 3) << 11 | @as(u16, color.g >> 2) << 5 | color.b >> 3;
}

test "palette packs NES colors as RGB565" {
    // 0x16 is (169, 39, 4).
    try std.testing.expectEqual(0b10101_001001_00000, palette[0x16]);
    try std.testing.expectEqual(0xFFFF, palette[0x30]);
}
