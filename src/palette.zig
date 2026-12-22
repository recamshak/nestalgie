//! 2C02G PPU output colors in 8-bit RGB, indexed by NES color index.
//! Frontends convert `rgb` to their own `Color` type at comptime.

pub const Rgb = struct { r: u8, g: u8, b: u8 };

/// The `.pal` file also holds the 448 color-emphasis variants after the first 64 entries.
pub const rgb: [64]Rgb = parse(@embedFile("./2C02G_wiki.pal"));

fn parse(comptime pal: []const u8) [64]Rgb {
    var colors: [64]Rgb = undefined;
    for (&colors, 0..) |*color, i| {
        color.* = .{ .r = pal[i * 3], .g = pal[i * 3 + 1], .b = pal[i * 3 + 2] };
    }
    return colors;
}

test "rgb matches the 2C02G wiki palette" {
    const std = @import("std");
    try std.testing.expectEqual(Rgb{ .r = 98, .g = 98, .b = 98 }, rgb[0x00]);
    try std.testing.expectEqual(Rgb{ .r = 169, .g = 39, .b = 4 }, rgb[0x16]);
    try std.testing.expectEqual(Rgb{ .r = 255, .g = 255, .b = 255 }, rgb[0x30]);
}
