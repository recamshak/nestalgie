//! Decides when changed levels are saved. Waiting for the end of a drag keeps flash writes rare.
const std = @import("std");
const Levels = @import("levels.zig").Levels;

const SavePolicy = @This();

const settle_time_us = 2 * std.time.us_per_s;

/// The caller updates it after a successful save.
stored: Levels,
latest: Levels,
/// Null once the last change has been handled, so a failed save is not repeated on every frame.
unhandled_change_us: ?i64 = null,

pub fn init(stored: Levels) SavePolicy {
    return .{ .stored = stored, .latest = stored };
}

/// Returns whether `levels` must be saved now. Runs once per frame.
pub fn update(self: *SavePolicy, levels: Levels, now_us: i64) bool {
    if (levels != self.latest) {
        self.latest = levels;
        self.unhandled_change_us = now_us;
        return false;
    }
    const change_us = self.unhandled_change_us orelse return false;
    if (now_us - change_us < settle_time_us) return false;
    self.unhandled_change_us = null;
    return levels != self.stored;
}

const TestRun = struct {
    const frame_us = 16_667;

    policy: SavePolicy = .init(.{}),
    now_us: i64 = 0,
    saves: u32 = 0,
    save_succeeds: bool = true,

    fn hold(self: *TestRun, brightness_percent: u8, duration_us: i64) void {
        const levels: Levels = .{ .brightness_percent = brightness_percent };
        const end_us = self.now_us + duration_us;
        while (self.now_us < end_us) : (self.now_us += frame_us) {
            if (!self.policy.update(levels, self.now_us)) continue;
            self.saves += 1;
            if (self.save_succeeds) self.policy.stored = levels;
        }
    }

    fn drag(self: *TestRun, from_percent: u8, to_percent: u8) void {
        var percent = from_percent;
        while (percent != to_percent) {
            if (percent < to_percent) percent += 1 else percent -= 1;
            self.hold(percent, 5 * frame_us);
        }
    }
};

test "unchanged levels are never saved" {
    var run: TestRun = .{};
    run.hold(50, 10 * std.time.us_per_s);
    try std.testing.expectEqual(0, run.saves);
}

test "a drag longer than the settle time causes one save two seconds after its last change" {
    var run: TestRun = .{};
    run.drag(50, 100);
    try std.testing.expect(run.now_us > settle_time_us);
    run.hold(100, settle_time_us - 200_000);
    try std.testing.expectEqual(0, run.saves);
    run.hold(100, 200_000);
    try std.testing.expectEqual(1, run.saves);
    run.hold(100, 10 * std.time.us_per_s);
    try std.testing.expectEqual(1, run.saves);
}

test "a drag that returns to the stored levels causes no save" {
    var run: TestRun = .{};
    run.drag(50, 70);
    run.drag(70, 50);
    run.hold(50, 10 * std.time.us_per_s);
    try std.testing.expectEqual(0, run.saves);
}

test "returning to the initial levels after a save causes another save" {
    var run: TestRun = .{};
    run.drag(50, 70);
    run.hold(70, 3 * std.time.us_per_s);
    run.drag(70, 50);
    run.hold(50, 3 * std.time.us_per_s);
    try std.testing.expectEqual(2, run.saves);
}

test "a failed save is attempted again only after the next change" {
    var run: TestRun = .{ .save_succeeds = false };
    run.drag(50, 70);
    run.hold(70, 10 * std.time.us_per_s);
    try std.testing.expectEqual(1, run.saves);
    run.drag(70, 71);
    run.drag(71, 70);
    run.hold(70, 3 * std.time.us_per_s);
    try std.testing.expectEqual(2, run.saves);
}

test "a volume change alone is saved" {
    var policy: SavePolicy = .init(.{});
    const levels: Levels = .{ .volume_percent = 60 };
    try std.testing.expect(!policy.update(levels, 0));
    try std.testing.expect(policy.update(levels, settle_time_us));
}
