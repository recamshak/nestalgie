const Timer = @import("./timer.zig").Timer;
const Sequence = @import("./timer.zig").Sequence;

timer_period: u11 = 0,
timer: Timer = .{},

linear_counter: u7 = 0,
linear_counter_reload_value: u7 = 0,
linear_counter_reload_flag: bool = false,
control_flag: bool = false, // Also acts as length counter halt flag

length_counter: u8 = 0,
sequencer_step: u5 = 0,
enabled: bool = false,

const Self = @This();

const sequence: Sequence(32) = .init(.{
    15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5,  4,  3,  2,  1,  0,
    0,  1,  2,  3,  4,  5,  6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
});

pub fn clockLengthCounter(self: *Self) void {
    if (self.enabled and !self.control_flag and self.length_counter > 0) {
        self.length_counter -= 1;
    }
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

/// Runs `cycles` CPU cycles and returns the sum of the output level over them.
pub fn advance(self: *Self, cycles: u32) u32 {
    const period_cycles = @as(u32, self.timer_period) + 1;
    const span = self.timer.advance(cycles, period_cycles);
    if (self.linear_counter == 0 or self.length_counter == 0) return self.getSample() * cycles;
    defer self.sequencer_step +%= @truncate(span.steps);
    return sequence.spanSum(self.sequencer_step, span, period_cycles);
}

pub fn getSample(self: *const Self) u8 {
    return sequence.levels[self.sequencer_step];
}

pub fn setEnabled(self: *Self, enabled: bool) void {
    self.enabled = enabled;
    if (!enabled) {
        self.length_counter = 0;
    }
}

pub fn getStatus(self: *const Self) bool {
    return self.length_counter > 0;
}
