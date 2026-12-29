//! Turns touch positions into the brightness and the volume, and decides when changed levels are saved.
const std = @import("std");
const Levels = @import("levels.zig").Levels;

const Settings = @This();

/// In fractions of the screen size. x grows to the right and y grows downward. Only differences between positions
/// matter, so the origin is arbitrary.
pub const Position = struct { x: f32, y: f32 };

pub const Sensitivities = struct {
    /// At 1, a drag across the full screen width covers the full range.
    brightness: f32,
    /// At 1, a drag across the full screen height covers the full range.
    volume: f32,
};

pub const Adjustment = union(enum) { brightness_percent: u8, volume_percent: u8 };

pub const Actions = struct {
    /// The level to apply now.
    apply: ?Adjustment,
    /// The levels to save now. `markSaved` must follow if that succeeds.
    save: ?Levels,
};

/// Waiting for the end of a drag keeps flash writes rare.
const settle_time_us = 2 * std.time.us_per_s;

sensitivities: Sensitivities,
swipe: Swipe = .{},
brightness: Level,
volume: Level,
stored: Levels,
/// Null once the last change has been handled, so a failed save is not repeated on every frame.
unhandled_change_us: ?i64 = null,

/// `stored` is already applied.
pub fn init(stored: Levels, sensitivities: Sensitivities) Settings {
    return .{
        .sensitivities = sensitivities,
        .brightness = .init(stored.brightness_percent),
        .volume = .init(stored.volume_percent),
        .stored = stored,
    };
}

/// Runs once per frame. `position` is null while the screen is not touched.
pub fn update(self: *Settings, position: ?Position, now_us: i64) Actions {
    const previous = self.current();
    const adjustment = self.adjust(position);
    if (self.current() != previous) self.unhandled_change_us = now_us;
    return .{ .apply = adjustment, .save = self.takeSettledLevels(now_us) };
}

/// Reports that `levels` were saved. Without this call, the save counts as failed and is attempted again only after the
/// next change.
pub fn markSaved(self: *Settings, levels: Levels) void {
    self.stored = levels;
}

fn adjust(self: *Settings, position: ?Position) ?Adjustment {
    switch (self.swipe.update(position) orelse return null) {
        .horizontal => |distance| {
            self.brightness.move(distance * self.sensitivities.brightness);
            return .{ .brightness_percent = self.brightness.percent() };
        },
        .vertical => |distance| {
            self.volume.move(-distance * self.sensitivities.volume);
            return .{ .volume_percent = self.volume.percent() };
        },
    }
}

fn takeSettledLevels(self: *Settings, now_us: i64) ?Levels {
    const change_us = self.unhandled_change_us orelse return null;
    if (now_us - change_us < settle_time_us) return null;
    self.unhandled_change_us = null;
    const levels = self.current();
    return if (levels != self.stored) levels else null;
}

fn current(self: Settings) Levels {
    return .{ .brightness_percent = self.brightness.percent(), .volume_percent = self.volume.percent() };
}

const Level = struct {
    /// Finer than a percent, so the small steps of a slow drag add up.
    ratio: f32,

    fn init(initial_percent: u8) Level {
        std.debug.assert(initial_percent <= 100);
        return .{ .ratio = @as(f32, @floatFromInt(initial_percent)) / 100 };
    }

    /// A `distance` of 1 covers the full range.
    fn move(self: *Level, distance: f32) void {
        self.ratio = std.math.clamp(self.ratio + distance, 0, 1);
    }

    fn percent(self: Level) u8 {
        return @intFromFloat(@round(self.ratio * 100));
    }
};

/// Turns the positions of successive frames into a drag along one axis.
const Swipe = struct {
    const Drag = union(enum) {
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

    fn update(self: *Swipe, position: ?Position) ?Drag {
        const latest = position orelse {
            self.touch = null;
            return null;
        };
        const touch = if (self.touch) |*touch| touch else {
            self.touch = .{ .reference = latest };
            return null;
        };
        const dx = latest.x - touch.reference.x;
        const dy = latest.y - touch.reference.y;
        const axis = touch.locked_axis orelse axisToLock(dx, dy) orelse return null;
        touch.* = .{ .reference = latest, .locked_axis = axis };
        return switch (axis) {
            .horizontal => .{ .horizontal = dx },
            .vertical => .{ .vertical = dy },
        };
    }

    fn axisToLock(dx: f32, dy: f32) ?Axis {
        if (@max(@abs(dx), @abs(dy)) < lock_distance) return null;
        return if (@abs(dx) >= @abs(dy)) .horizontal else .vertical;
    }
};

/// Drags in steps of one frame, starting from 50% brightness and 50% volume.
const TestRun = struct {
    const frame_us = 16_667;

    settings: Settings = .init(.{}, .{ .brightness = 1, .volume = 1 }),
    now_us: i64 = 0,

    /// Checks that no save is requested while the screen is in use.
    fn touch(self: *TestRun, position: ?Position) !?Adjustment {
        self.now_us += frame_us;
        const actions = self.settings.update(position, self.now_us);
        try std.testing.expectEqual(null, actions.save);
        return actions.apply;
    }

    /// Returns the level after the last of `positions`, or null if that position changes none.
    fn drag(self: *TestRun, positions: []const Position) !?Adjustment {
        _ = try self.touch(null);
        var adjustment: ?Adjustment = null;
        for (positions) |position| adjustment = try self.touch(position);
        return adjustment;
    }

    /// Checks that no save is requested until the settle time has passed. Returns the levels to save then.
    fn settle(self: *TestRun) !?Levels {
        const change_us = self.now_us;
        try std.testing.expectEqual(null, self.settings.update(null, change_us + settle_time_us - 1).save);
        self.now_us = change_us + settle_time_us;
        return self.settings.update(null, self.now_us).save;
    }

    fn expectNoSaveForTenSeconds(self: *TestRun) !void {
        const end_us = self.now_us + 10 * std.time.us_per_s;
        while (self.now_us < end_us) : (self.now_us += frame_us) {
            try std.testing.expectEqual(null, self.settings.update(null, self.now_us).save);
        }
    }
};

const center: Position = .{ .x = 0.5, .y = 0.5 };

test "a dragged level is applied at once and saved when it settles, and a failed save waits for the next change" {
    var run: TestRun = .{};
    try std.testing.expectEqual(Adjustment{ .volume_percent = 60 }, try run.drag(&.{ center, .{ .x = 0.5, .y = 0.4 } }));
    try std.testing.expectEqual(Levels{ .brightness_percent = 50, .volume_percent = 60 }, try run.settle());
    // The save fails, so `markSaved` is not called.
    try run.expectNoSaveForTenSeconds();

    try std.testing.expectEqual(Adjustment{ .brightness_percent = 70 }, try run.drag(&.{ center, .{ .x = 0.7, .y = 0.5 } }));
    const levels: Levels = .{ .brightness_percent = 70, .volume_percent = 60 };
    try std.testing.expectEqual(levels, try run.settle());
    run.settings.markSaved(levels);
    try run.expectNoSaveForTenSeconds();
}

test "a drag that returns to the levels of a failed save causes another save" {
    var run: TestRun = .{};
    const levels: Levels = .{ .brightness_percent = 70 };
    _ = try run.drag(&.{ center, .{ .x = 0.7, .y = 0.5 } });
    try std.testing.expectEqual(levels, try run.settle());
    _ = try run.drag(&.{ center, .{ .x = 0.6, .y = 0.5 }, center });
    try std.testing.expectEqual(levels, try run.settle());
}

test "a drag longer than the settle time is saved once, two seconds after its last change" {
    var run: TestRun = .{};
    const frames = 200;
    comptime std.debug.assert(frames * TestRun.frame_us > settle_time_us);
    _ = try run.touch(.{ .x = 0, .y = 0.5 });
    for (0..frames) |frame| _ = try run.touch(.{ .x = if (frame % 2 == 0) 0.1 else 0.2, .y = 0.5 });
    const levels = try run.settle() orelse return error.NoSave;
    run.settings.markSaved(levels);
    try run.expectNoSaveForTenSeconds();
}

test "a drag that returns to the stored levels causes no save" {
    var run: TestRun = .{};
    _ = try run.drag(&.{ center, .{ .x = 0.7, .y = 0.5 }, center });
    try run.expectNoSaveForTenSeconds();
}

test "returning to the initial levels after a save causes another save" {
    var run: TestRun = .{};
    _ = try run.drag(&.{ center, .{ .x = 0.7, .y = 0.5 } });
    run.settings.markSaved(try run.settle() orelse return error.NoSave);
    _ = try run.drag(&.{ center, .{ .x = 0.3, .y = 0.5 } });
    try std.testing.expectEqual(Levels{}, try run.settle());
}

test "dragging up raises the volume and dragging down lowers it to silence" {
    var run: TestRun = .{};
    try std.testing.expectEqual(Adjustment{ .volume_percent = 80 }, try run.drag(&.{ .{ .x = 0.5, .y = 0.9 }, .{ .x = 0.5, .y = 0.6 } }));
    try std.testing.expectEqual(Adjustment{ .volume_percent = 0 }, try run.drag(&.{ .{ .x = 0.5, .y = 0.1 }, .{ .x = 0.5, .y = 0.95 } }));
}

test "dragging right raises the brightness and dragging left lowers it" {
    var run: TestRun = .{};
    try std.testing.expectEqual(Adjustment{ .brightness_percent = 80 }, try run.drag(&.{ .{ .x = 0.1, .y = 0.5 }, .{ .x = 0.4, .y = 0.5 } }));
    try std.testing.expectEqual(Adjustment{ .brightness_percent = 20 }, try run.drag(&.{ .{ .x = 0.7, .y = 0.5 }, .{ .x = 0.1, .y = 0.5 } }));
}

test "a drag that turns to the other axis keeps changing the same setting" {
    var run: TestRun = .{};
    try std.testing.expectEqual(Adjustment{ .volume_percent = 60 }, try run.drag(&.{ center, .{ .x = 0.52, .y = 0.4 }, .{ .x = 0.9, .y = 0.4 } }));
    try std.testing.expectEqual(Adjustment{ .brightness_percent = 60 }, try run.drag(&.{ center, .{ .x = 0.6, .y = 0.5 }, .{ .x = 0.6, .y = 0.1 } }));
}

test "each setting has its own sensitivity" {
    var run: TestRun = .{ .settings = .init(.{}, .{ .brightness = 2, .volume = 0.5 }) };
    try std.testing.expectEqual(Adjustment{ .brightness_percent = 70 }, try run.drag(&.{ center, .{ .x = 0.6, .y = 0.5 } }));
    try std.testing.expectEqual(Adjustment{ .volume_percent = 60 }, try run.drag(&.{ center, .{ .x = 0.5, .y = 0.3 } }));
}

test "a tap with jitter below the lock distance changes nothing" {
    var run: TestRun = .{};
    _ = try run.touch(center);
    for ([_]f32{ 0.54, 0.46, 0.54, 0.5 }) |coordinate| {
        try std.testing.expectEqual(null, try run.touch(.{ .x = coordinate, .y = 1 - coordinate }));
    }
    try run.expectNoSaveForTenSeconds();
}

test "slow movement counts from the landing point once it adds up to the lock distance" {
    var run: TestRun = .{};
    try std.testing.expectEqual(null, try run.drag(&.{ center, .{ .x = 0.53, .y = 0.5 } }));
    try std.testing.expectEqual(Adjustment{ .brightness_percent = 56 }, try run.touch(.{ .x = 0.56, .y = 0.5 }));
}

test "steps below a percent add up" {
    var run: TestRun = .{};
    var adjustment = try run.drag(&.{ .{ .x = 0, .y = 0.5 }, .{ .x = 0.1, .y = 0.5 } });
    for (1..101) |step| {
        adjustment = try run.touch(.{ .x = 0.1 + @as(f32, @floatFromInt(step)) / 1000, .y = 0.5 });
    }
    try std.testing.expectEqual(Adjustment{ .brightness_percent = 70 }, adjustment);
}

test "a level clamps at both ends and leaves them as soon as the direction reverses" {
    var run: TestRun = .{};
    _ = try run.touch(.{ .x = 0, .y = 0.5 });
    for ([_]struct { x: f32, percent: u8 }{
        .{ .x = 0.9, .percent = 100 },
        .{ .x = 0.8, .percent = 90 },
        .{ .x = -0.3, .percent = 0 },
        .{ .x = -0.2, .percent = 10 },
    }) |step| {
        try std.testing.expectEqual(Adjustment{ .brightness_percent = step.percent }, try run.touch(.{ .x = step.x, .y = 0.5 }));
    }
}
