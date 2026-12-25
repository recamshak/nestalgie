//! Turns the touch positions of successive frames into a drag along one axis.
const std = @import("std");

const Swipe = @This();

/// In fractions of the screen size. x grows to the right and y grows downward. Only differences between positions
/// matter, so the origin is arbitrary.
pub const Position = struct { x: f32, y: f32 };

pub const Drag = union(enum) {
    /// Distance since the previous update, positive to the right.
    horizontal: f32,
    /// Distance since the previous update, positive downward.
    vertical: f32,
};

const Axis = std.meta.Tag(Drag);

const lock_distance = 0.05;

touch: ?struct {
    /// The landing point until the axis locks, then the position of the previous update.
    reference: Position,
    locked_axis: ?Axis = null,
} = null,

/// `position` is null while the screen is not touched.
pub fn update(self: *Swipe, position: ?Position) ?Drag {
    const current = position orelse {
        self.touch = null;
        return null;
    };
    const touch = if (self.touch) |*touch| touch else {
        self.touch = .{ .reference = current };
        return null;
    };
    const dx = current.x - touch.reference.x;
    const dy = current.y - touch.reference.y;
    const axis = touch.locked_axis orelse axisToLock(dx, dy) orelse return null;
    touch.* = .{ .reference = current, .locked_axis = axis };
    return switch (axis) {
        .horizontal => .{ .horizontal = dx },
        .vertical => .{ .vertical = dy },
    };
}

fn axisToLock(dx: f32, dy: f32) ?Axis {
    if (@max(@abs(dx), @abs(dy)) < lock_distance) return null;
    return if (@abs(dx) >= @abs(dy)) .horizontal else .vertical;
}

fn expectDrag(expected: Drag, actual: ?Drag) !void {
    const drag = actual orelse return error.NoDrag;
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(drag));
    switch (drag) {
        .horizontal => |distance| try std.testing.expectApproxEqAbs(expected.horizontal, distance, 0.0001),
        .vertical => |distance| try std.testing.expectApproxEqAbs(expected.vertical, distance, 0.0001),
    }
}

test "a horizontal drag reports the distance from the landing point and stays horizontal until the lift" {
    var swipe: Swipe = .{};
    try std.testing.expectEqual(null, swipe.update(.{ .x = 0.7, .y = 0.5 }));
    try expectDrag(.{ .horizontal = -0.1 }, swipe.update(.{ .x = 0.6, .y = 0.5 }));
    try expectDrag(.{ .horizontal = 0.02 }, swipe.update(.{ .x = 0.62, .y = 0.9 }));
}

test "a vertical drag stays vertical until the lift" {
    var swipe: Swipe = .{};
    _ = swipe.update(.{ .x = 0.5, .y = 0.5 });
    try expectDrag(.{ .vertical = -0.1 }, swipe.update(.{ .x = 0.52, .y = 0.4 }));
    try expectDrag(.{ .vertical = 0 }, swipe.update(.{ .x = 0.9, .y = 0.4 }));
}

test "a tap with jitter below the lock distance is no drag" {
    var swipe: Swipe = .{};
    _ = swipe.update(.{ .x = 0.5, .y = 0.5 });
    for ([_]f32{ 0.54, 0.46, 0.54, 0.5 }) |coordinate| {
        try std.testing.expectEqual(null, swipe.update(.{ .x = coordinate, .y = 1 - coordinate }));
    }
    try std.testing.expectEqual(null, swipe.update(null));
}

test "slow movement locks once it adds up to the lock distance" {
    var swipe: Swipe = .{};
    _ = swipe.update(.{ .x = 0.5, .y = 0.5 });
    try std.testing.expectEqual(null, swipe.update(.{ .x = 0.53, .y = 0.5 }));
    try expectDrag(.{ .horizontal = 0.06 }, swipe.update(.{ .x = 0.56, .y = 0.5 }));
}

test "a touch after a lift starts a new drag that can take the other axis" {
    var swipe: Swipe = .{};
    _ = swipe.update(.{ .x = 0.1, .y = 0.1 });
    _ = swipe.update(.{ .x = 0.3, .y = 0.1 });
    try std.testing.expectEqual(null, swipe.update(null));
    try std.testing.expectEqual(null, swipe.update(.{ .x = 0.9, .y = 0.8 }));
    try expectDrag(.{ .vertical = 0.1 }, swipe.update(.{ .x = 0.9, .y = 0.9 }));
}
