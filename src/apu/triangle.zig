const Timer = @import("./timer.zig").Timer;
const Sequence = @import("./timer.zig").Sequence;
const LengthCounter = @import("./length_counter.zig").LengthCounter;

/// `$4008`.
pub const Control = packed struct(u8) {
    linear_counter_reload_value: u7 = 0,
    /// Halts the length counter and keeps the linear counter reloading.
    control_flag: bool = false,
};

/// `$400B`.
pub const TimerHigh = packed struct(u8) {
    period_high: u3,
    length_index: u5,
};

timer_period: u11 = 0,
timer: Timer = .{},

linear_counter: u7 = 0,
linear_counter_reload_value: u7 = 0,
linear_counter_reload_flag: bool = false,
control_flag: bool = false,

length_counter: LengthCounter = .{},
sequencer_step: u5 = 0,

const Self = @This();

pub fn transferState(self: *Self, stream: anytype) !void {
    try stream.values(.{
        &self.timer_period,
        &self.timer,
        &self.linear_counter,
        &self.linear_counter_reload_value,
        &self.linear_counter_reload_flag,
        &self.control_flag,
        &self.length_counter,
        &self.sequencer_step,
    });
}

const sequence: Sequence(32) = .init(.{
    15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5,  4,  3,  2,  1,  0,
    0,  1,  2,  3,  4,  5,  6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
});

pub fn writeControl(self: *Self, value: Control) void {
    self.control_flag = value.control_flag;
    self.length_counter.halted = value.control_flag;
    self.linear_counter_reload_value = value.linear_counter_reload_value;
}

pub fn writeTimerLow(self: *Self, value: u8) void {
    self.timer_period = self.timer_period & 0x700 | value;
}

pub fn writeTimerHigh(self: *Self, value: TimerHigh) void {
    self.timer_period = self.timer_period & 0x0FF | @as(u11, value.period_high) << 8;
    self.length_counter.load(value.length_index);
    self.linear_counter_reload_flag = true;
}

pub fn clockLinearCounter(self: *Self) void {
    if (self.linear_counter_reload_flag) {
        self.linear_counter = self.linear_counter_reload_value;
    } else if (self.linear_counter > 0) {
        self.linear_counter -= 1;
    }

    if (!self.control_flag) {
        self.linear_counter_reload_flag = false;
    }
}

pub fn setEnabled(self: *Self, enabled: bool) void {
    self.length_counter.setEnabled(enabled);
}

/// Runs `cycles` CPU cycles and returns the sum of the output level over them.
pub fn advance(self: *Self, cycles: u32) u32 {
    const period_cycles = @as(u32, self.timer_period) + 1;
    const span = self.timer.advance(cycles, period_cycles);
    if (self.linear_counter == 0 or !self.length_counter.isActive()) return self.getSample() * cycles;
    defer self.sequencer_step +%= @truncate(span.steps);
    return sequence.spanSum(self.sequencer_step, span, period_cycles);
}

pub fn getSample(self: *const Self) u8 {
    return sequence.levels[self.sequencer_step];
}

const testing = @import("std").testing;

const started_period = 0x102;
const started_step_cycles = started_period + 1;

/// Starts a triangle whose linear counter runs out after `linear_counter` quarter frames.
fn startedTriangle(linear_counter: u7) Self {
    var triangle: Self = .{};
    triangle.setEnabled(true);
    triangle.writeControl(.{ .linear_counter_reload_value = linear_counter });
    triangle.writeTimerLow(started_period & 0xFF);
    triangle.writeTimerHigh(.{ .period_high = started_period >> 8, .length_index = 3 }); // loads 2
    triangle.clockLinearCounter();
    return triangle;
}

/// Returns whether the waveform moves over one step period.
fn isRunning(triangle: *Self) bool {
    const before = triangle.sequencer_step;
    _ = triangle.advance(started_step_cycles);
    return triangle.sequencer_step != before;
}

test "a triangle wave falls and rises one level every period + 1 CPU cycles" {
    var triangle = startedTriangle(1);
    // The timer starts one cycle from a step, so every batch begins with one.
    const next_levels = [_]u8{ 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 15, 14 };
    for (next_levels) |level| {
        try testing.expectEqual(@as(u32, level) * started_step_cycles, triangle.advance(started_step_cycles));
    }
}

test "a triangle channel holds its level once its length counter runs out" {
    var triangle = startedTriangle(127);
    for (0..5) |_| try testing.expect(isRunning(&triangle));
    for (0..2) |_| triangle.length_counter.clock();
    try testing.expect(!isRunning(&triangle));
    try testing.expectEqual(10 * 100, triangle.advance(100));
}

test "the linear counter stops the triangle after its reload value in quarter frames" {
    var triangle = startedTriangle(2);
    triangle.clockLinearCounter();
    try testing.expect(isRunning(&triangle));
    triangle.clockLinearCounter();
    try testing.expect(!isRunning(&triangle));

    triangle.writeTimerHigh(.{ .period_high = started_period >> 8, .length_index = 3 });
    triangle.clockLinearCounter();
    try testing.expect(isRunning(&triangle));
}

test "the control flag of $4008 halts the length counter and keeps the linear counter reloading" {
    var triangle = startedTriangle(1);
    triangle.writeControl(.{ .linear_counter_reload_value = 1, .control_flag = true });
    triangle.writeTimerHigh(.{ .period_high = started_period >> 8, .length_index = 3 });
    for (0..5) |_| {
        triangle.clockLinearCounter();
        triangle.length_counter.clock();
    }
    try testing.expect(isRunning(&triangle));
}
