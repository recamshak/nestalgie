const std = @import("std");

pub const width = 256;
pub const height = 240;

pub const Scanline = [width]u16;

/// Rows `y_start` to `y_end - 1` of the picture, ready to send to the LCD.
pub const Band = struct {
    y_start: u8,
    y_end: u8,
    rows: []const Scanline,
};

/// Splits the 240 scanlines of a frame into bands of `band_height` rows and alternates between
/// two buffers so that the PPU fills one band while the other is sent to the LCD.
pub fn BandBuffers(comptime band_height: u8) type {
    std.debug.assert(band_height >= 1 and band_height <= height);

    return struct {
        const Self = @This();

        pub const Buffer = [band_height]Scanline;
        pub const buffer_count = 2;

        buffers: [buffer_count]*Buffer,
        active: u1 = 0,

        pub fn init(buffers: [buffer_count]*Buffer) Self {
            return .{ .buffers = buffers };
        }

        /// Whether scanline `y` is the first one written into the active buffer.
        pub fn startsBand(y: u8) bool {
            return y % band_height == 0;
        }

        pub fn scanline(self: *Self, y: u8) *Scanline {
            return &self.buffers[self.active][y % band_height];
        }

        /// Returns the band that scanline `y` completes and switches to the other buffer.
        pub fn endScanline(self: *Self, y: u8) ?Band {
            const y_end = y + 1;
            if (y_end % band_height != 0 and y_end != height) return null;

            const y_start = y - y % band_height;
            const band: Band = .{ .y_start = y_start, .y_end = y_end, .rows = self.buffers[self.active][0 .. y_end - y_start] };
            self.active +%= 1;
            return band;
        }
    };
}

fn expectFrameBands(comptime band_height: u8, expected_band_starts: []const u8) !void {
    const Bands = BandBuffers(band_height);
    var memory: [2]Bands.Buffer = undefined;
    var bands: Bands = .init(.{ &memory[0], &memory[1] });

    for (0..2) |_| {
        var band_index: usize = 0;
        for (0..height) |line| {
            const y: u8 = @intCast(line);
            const pixels = bands.scanline(y);
            try std.testing.expectEqual(y == expected_band_starts[band_index], Bands.startsBand(y));
            @memset(pixels, y);
            const band = bands.endScanline(y) orelse continue;

            const band_end = if (band_index + 1 < expected_band_starts.len) expected_band_starts[band_index + 1] else height;
            try std.testing.expectEqual(expected_band_starts[band_index], band.y_start);
            try std.testing.expectEqual(band_end, band.y_end);
            for (band.rows, band.y_start..) |row, row_y| {
                try std.testing.expectEqual(@as(Scanline, @splat(@intCast(row_y))), row);
            }
            band_index += 1;
        }
        try std.testing.expectEqual(expected_band_starts.len, band_index);
    }
}

test "bands that divide the frame flush every band_height scanlines" {
    try expectFrameBands(80, &.{ 0, 80, 160 });
}

test "the last band is shorter when band_height does not divide 240" {
    try expectFrameBands(70, &.{ 0, 70, 140, 210 });
}

test "single scanline and full frame bands" {
    var starts: [height]u8 = undefined;
    for (&starts, 0..) |*start, y| start.* = @intCast(y);
    try expectFrameBands(1, &starts);
    try expectFrameBands(240, &.{0});
}

test "consecutive bands alternate buffers" {
    const Bands = BandBuffers(100);
    var memory: [2]Bands.Buffer = undefined;
    var bands: Bands = .init(.{ &memory[0], &memory[1] });

    try std.testing.expectEqual(&memory[0][0], bands.scanline(0));
    try std.testing.expectEqual(&memory[0][99], bands.scanline(99));
    _ = bands.endScanline(99).?;
    try std.testing.expectEqual(&memory[1][0], bands.scanline(100));
    _ = bands.endScanline(199).?;
    try std.testing.expectEqual(&memory[0][0], bands.scanline(200));
    // The third band ends the frame, so the next frame starts in the other buffer.
    _ = bands.endScanline(239).?;
    try std.testing.expectEqual(&memory[1][0], bands.scanline(0));
}
