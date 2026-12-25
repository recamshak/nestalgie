//! A setting from 0% to 100% that drags change.
const std = @import("std");

const Level = @This();

/// Finer than a percent, so the small steps of a slow drag add up.
ratio: f32,

pub fn init(initial_percent: u8) Level {
    std.debug.assert(initial_percent <= 100);
    return .{ .ratio = @as(f32, @floatFromInt(initial_percent)) / 100 };
}

/// A `distance` of 1 covers the full range.
pub fn move(self: *Level, distance: f32) void {
    self.ratio = std.math.clamp(self.ratio + distance, 0, 1);
}

pub fn percent(self: Level) u8 {
    return @intFromFloat(@round(self.ratio * 100));
}

test "a move is relative to the current level" {
    var level: Level = .init(50);
    level.move(0.25);
    try std.testing.expectEqual(75, level.percent());
    level.move(-0.5);
    try std.testing.expectEqual(25, level.percent());
}

test "steps below a percent add up" {
    var level: Level = .init(50);
    for (0..100) |_| level.move(0.001);
    try std.testing.expectEqual(60, level.percent());
}

test "the level clamps at both ends and leaves them as soon as the direction reverses" {
    var level: Level = .init(50);
    level.move(3);
    try std.testing.expectEqual(100, level.percent());
    level.move(-0.1);
    try std.testing.expectEqual(90, level.percent());
    level.move(-3);
    try std.testing.expectEqual(0, level.percent());
    level.move(0.1);
    try std.testing.expectEqual(10, level.percent());
}
