//! Changes the brightness and the volume by the drags on the touch screen.
const std = @import("std");
const Level = @import("Level.zig");
const Swipe = @import("Swipe.zig");

const TouchControls = @This();

pub const Setting = enum { brightness, volume };

swipe: Swipe = .{},
brightness: Level,
volume: Level,
/// Range of a level that a drag across the full screen covers. At 1, it is the full range.
sensitivity: f32,

/// `position` is null while the screen is not touched. Returns the setting that the touch adjusts.
pub fn update(self: *TouchControls, position: ?Swipe.Position) ?Setting {
    switch (self.swipe.update(position) orelse return null) {
        .horizontal => |distance| {
            self.brightness.move(distance * self.sensitivity);
            return .brightness;
        },
        .vertical => |distance| {
            self.volume.move(-distance * self.sensitivity);
            return .volume;
        },
    }
}

fn expectLevelsAfterDrag(expected_brightness: u8, expected_volume: u8, sensitivity: f32, positions: []const Swipe.Position) !void {
    var controls: TouchControls = .{ .brightness = .init(50), .volume = .init(50), .sensitivity = sensitivity };
    for (positions) |position| _ = controls.update(position);
    try std.testing.expectEqual(expected_brightness, controls.brightness.percent());
    try std.testing.expectEqual(expected_volume, controls.volume.percent());
}

test "dragging up raises the volume and dragging down lowers it to silence" {
    try expectLevelsAfterDrag(50, 80, 1, &.{ .{ .x = 0.5, .y = 0.9 }, .{ .x = 0.5, .y = 0.6 } });
    try expectLevelsAfterDrag(50, 0, 1, &.{ .{ .x = 0.5, .y = 0.1 }, .{ .x = 0.5, .y = 0.9 } });
}

test "dragging right raises the brightness and dragging left lowers it" {
    try expectLevelsAfterDrag(80, 50, 1, &.{ .{ .x = 0.1, .y = 0.5 }, .{ .x = 0.4, .y = 0.5 } });
    try expectLevelsAfterDrag(20, 50, 1, &.{ .{ .x = 0.4, .y = 0.5 }, .{ .x = 0.1, .y = 0.5 } });
}

test "a drag that turns to the other axis keeps changing the same setting" {
    try expectLevelsAfterDrag(50, 60, 1, &.{ .{ .x = 0.5, .y = 0.5 }, .{ .x = 0.5, .y = 0.4 }, .{ .x = 0.9, .y = 0.4 } });
    try expectLevelsAfterDrag(60, 50, 1, &.{ .{ .x = 0.5, .y = 0.5 }, .{ .x = 0.6, .y = 0.5 }, .{ .x = 0.6, .y = 0.1 } });
}

test "the sensitivity scales both axes" {
    try expectLevelsAfterDrag(50, 70, 2, &.{ .{ .x = 0.5, .y = 0.5 }, .{ .x = 0.5, .y = 0.4 } });
    try expectLevelsAfterDrag(70, 50, 2, &.{ .{ .x = 0.5, .y = 0.5 }, .{ .x = 0.6, .y = 0.5 } });
}
