//! Draws the screenshot of a save at its full size, with text over it.
const font = @import("./font.zig");
const frontend_contract = @import("./frontend.zig");
const text_grid = @import("./text_grid.zig");
const Screenshot = @import("./save_file.zig").Screenshot;

pub const OverlaidText = struct {
    /// Line of the text grid.
    line: usize,
    column: usize = 0,
    /// Printable ASCII that fits in the line.
    chars: []const u8,
    /// NES color index.
    color: u8 = text_grid.white,
};

/// Draws the visible scanlines of one frame through the scanline functions of `frontend`. The picture is black without
/// a screenshot.
pub fn draw(frontend: anytype, screenshot: ?*const Screenshot, texts: []const OverlaidText) void {
    const visible = frontend_contract.visibleScanlineRange(@TypeOf(frontend.*));
    const black = frontend.palette[text_grid.black];
    for (visible.first..@as(usize, visible.last) + 1) |y| {
        const pixels = frontend.beginScanline(@intCast(y));
        if (screenshot) |rows| {
            for (pixels, rows[y]) |*pixel, color_index| pixel.* = frontend.palette[color_index];
        } else {
            @memset(pixels, black);
        }
        for (texts) |text| {
            const top = text_grid.margin + text.line * font.glyph_size;
            if (y < top or y >= top + font.glyph_size) continue;
            text_grid.drawGlyphRow(pixels[text.column * font.glyph_size ..], text.chars, y - top, frontend.palette[text.color], black);
        }
        frontend.endScanline(@intCast(y));
    }
}
