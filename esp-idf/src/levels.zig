//! The brightness and the volume as one integer, so that saving both writes a single NVS entry.
const std = @import("std");

pub const Levels = packed struct(u16) {
    brightness_percent: u8 = 50,
    volume_percent: u8 = 50,

    pub fn encode(self: Levels) u16 {
        return @bitCast(self);
    }

    /// Returns null if `encoded` holds a level above 100%.
    pub fn decode(encoded: u16) ?Levels {
        const levels: Levels = @bitCast(encoded);
        if (levels.brightness_percent > 100 or levels.volume_percent > 100) return null;
        return levels;
    }
};

test "both levels survive encoding" {
    for ([_]Levels{
        .{ .brightness_percent = 0, .volume_percent = 100 },
        .{ .brightness_percent = 100, .volume_percent = 0 },
        .{ .brightness_percent = 30, .volume_percent = 70 },
    }) |levels| try std.testing.expectEqual(levels, Levels.decode(levels.encode()));
}

test "a level above 100% is rejected" {
    try std.testing.expectEqual(null, Levels.decode((Levels{ .brightness_percent = 101 }).encode()));
    try std.testing.expectEqual(null, Levels.decode((Levels{ .volume_percent = 101 }).encode()));
}
