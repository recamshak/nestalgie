//! Places lines of 8x8 characters on rows 8 to 231 of the picture, the area visible on NTSC.
const font = @import("./font.zig");

const screen_width = 256;
pub const screen_height = 240;
pub const margin = 8;
pub const line_length = (screen_width - 2 * margin) / font.glyph_size;
pub const line_count = (screen_height - 2 * margin) / font.glyph_size;
pub const bottom_line = line_count - 1;

/// NES color indices.
pub const black = 0x0F;
pub const white = 0x30;
pub const light_red = 0x26;

/// Color of the button hints on every screen.
pub const hint_color = light_red;

/// Draws one row of pixels of the printable `chars` from the left margin. Pixels outside their cells keep their color.
pub fn drawGlyphRow(pixels: anytype, chars: []const u8, glyph_row: usize, ink: anytype, paper: @TypeOf(ink)) void {
    for (chars, 0..) |char, column| {
        const bits = font.glyph(char)[glyph_row];
        const cell = pixels[margin + column * font.glyph_size ..][0..font.glyph_size];
        for (cell, 0..) |*pixel, x| pixel.* = if (bits >> @intCast(x) & 1 == 1) ink else paper;
    }
}
