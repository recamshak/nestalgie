const Envelope = @import("./envelope.zig").Envelope;
const length_counter_loads = @import("./length_counter.zig").loads;

pub const Duty = enum(u2) {
    one_eighth = 0,
    one_quarter = 1,
    one_half = 2,
    three_quarter = 3,
};

/// `$4000` and `$4004`.
pub const Control = packed struct(u8) {
    envelope: Envelope.Control = .{},
    duty: Duty = .one_eighth,
};

/// `$4003` and `$4007`.
pub const TimerHigh = packed struct(u8) {
    period_high: u3,
    length_index: u5,
};

/// `$4001` and `$4005`.
pub const SweepControl = packed struct(u8) {
    shift: u3 = 0,
    negate: bool = false,
    period: u3 = 0,
    enabled: bool = false,
};

const Sweep = struct {
    enabled: bool = false,
    mode: SweepMode = .increase,
    shift: u3 = 0,
    period: u8 = 0,
    counter: u8 = 0,
};

pub const SweepMode = enum {
    increase,
    ones_complement,
    twos_complement,
};

/// Indexed by duty, then by sequencer step. The sequencer steps downward from 0, so it plays index 0, 7, 6, ..., 1.
const duty_sequences = [4][8]u1{
    .{ 0, 1, 0, 0, 0, 0, 0, 0 },
    .{ 0, 1, 1, 0, 0, 0, 0, 0 },
    .{ 0, 1, 1, 1, 1, 0, 0, 0 },
    .{ 1, 0, 0, 1, 1, 1, 1, 1 },
};

period_counter: u16 = 0,
period: u16 = 0,
envelope: Envelope = .{},
sweep: Sweep = .{},
length_counter: u8 = 0,
length_counter_halt: bool = false,
duty: Duty = .one_eighth,
sequencer_step: u3 = 0,

const Self = @This();

pub fn writeControl(self: *Self, value: Control) void {
    self.envelope.control = value.envelope;
    self.length_counter_halt = value.envelope.loop;
    self.duty = value.duty;
}

/// `negate_mode` is `.ones_complement` for pulse 1 and `.twos_complement` for pulse 2.
pub fn writeSweep(self: *Self, value: SweepControl, negate_mode: SweepMode) void {
    self.sweep = .{
        .enabled = value.enabled,
        .mode = if (value.negate) negate_mode else .increase,
        .shift = value.shift,
        .period = value.period,
        .counter = value.period,
    };
}

pub fn writeTimerLow(self: *Self, value: u8) void {
    self.period = self.period & 0x700 | value;
}

pub fn writeTimerHigh(self: *Self, value: TimerHigh) void {
    self.period = self.period & 0x0FF | @as(u11, value.period_high) << 8;
    self.length_counter = length_counter_loads[value.length_index];
    self.sequencer_step = 0;
    self.envelope.restart();
}

pub fn tick(self: *Self) void {
    self.period_counter -|= 1;
    if (self.period_counter == 0) {
        self.period_counter = self.period;
        self.sequencer_step -%= 1;
    }
}

pub fn clockLengthCounter(self: *Self) void {
    if (self.length_counter > 0 and !self.length_counter_halt) {
        self.length_counter -= 1;
    }
}

pub fn clockSweep(self: *Self) void {
    if (self.sweep.counter > 0) {
        self.sweep.counter -= 1;
    } else {
        if (self.sweep.enabled) {
            const sweep = (self.period & 0x07FF) >> self.sweep.shift;
            switch (self.sweep.mode) {
                .increase => self.period +%= sweep,
                .ones_complement => self.period -|= sweep + 1,
                .twos_complement => self.period -|= sweep,
            }
            if (self.period < 8 or self.period > 0x07FF) {
                self.sweep.enabled = false;
            }
        }
        self.sweep.counter = self.sweep.period;
    }
    // TODO: check https://forums.nesdev.org/viewtopic.php?p=1402&sid=51e61abf6df9a49d6c7b9f63bdf26092#p1402
}

pub fn getSample(self: *Self) u8 {
    if (self.length_counter == 0 or self.period < 8 or self.period > 0x07FF) return 0;
    return self.envelope.volume() * duty_sequences[@intFromEnum(self.duty)][self.sequencer_step];
}

const testing = @import("std").testing;

const started_tone_period = 8;

fn startedTone(duty: Duty) Self {
    var pulse: Self = .{};
    pulse.writeControl(.{ .envelope = .{ .volume_or_period = 15, .constant_volume = true }, .duty = duty });
    pulse.writeTimerLow(started_tone_period);
    pulse.writeTimerHigh(.{ .period_high = 0, .length_index = 1 });
    // The first tick finds the timer divider at 0, so it steps once and aligns later steps on `started_tone_period` ticks.
    pulse.tick();
    return pulse;
}

fn advanceSteps(pulse: *Self, steps: usize) void {
    for (0..steps * started_tone_period) |_| pulse.tick();
}

fn expectSameWaveform(expected: *Self, actual: *Self) !void {
    for (0..64) |_| {
        expected.tick();
        actual.tick();
        try testing.expectEqual(expected.getSample(), actual.getSample());
    }
}

test "a duty write in the middle of a wave keeps its phase" {
    var with_new_duty = startedTone(.three_quarter);
    var switched_duty = startedTone(.one_eighth);
    advanceSteps(&with_new_duty, 3);
    advanceSteps(&switched_duty, 3);

    switched_duty.writeControl(.{ .envelope = .{ .volume_or_period = 15, .constant_volume = true }, .duty = .three_quarter });

    try expectSameWaveform(&with_new_duty, &switched_duty);
}

test "a timer high write restarts the waveform position" {
    var restarted = startedTone(.one_quarter);
    var wrapped_around = startedTone(.one_quarter);
    advanceSteps(&restarted, 3);
    advanceSteps(&wrapped_around, 7);

    restarted.writeTimerHigh(.{ .period_high = 0, .length_index = 1 });

    try expectSameWaveform(&wrapped_around, &restarted);
}

const decaying_control: Control = .{ .envelope = .{ .volume_or_period = 0 }, .duty = .one_half };

test "repeated control writes with the same value leave the decay level unchanged" {
    var pulse: Self = .{};
    pulse.writeControl(decaying_control);
    pulse.writeTimerHigh(.{ .period_high = 0, .length_index = 1 });
    for (0..4) |_| pulse.envelope.clock();
    try testing.expectEqual(12, pulse.envelope.volume());

    for (0..3) |_| pulse.writeControl(decaying_control);
    try testing.expectEqual(12, pulse.envelope.volume());

    pulse.envelope.clock();
    try testing.expectEqual(11, pulse.envelope.volume());
}

test "a timer high write reloads the envelope on its next clock" {
    var pulse: Self = .{};
    pulse.writeControl(decaying_control);
    pulse.writeTimerHigh(.{ .period_high = 0, .length_index = 1 });
    for (0..4) |_| pulse.envelope.clock();

    pulse.writeTimerHigh(.{ .period_high = 0, .length_index = 1 });
    try testing.expectEqual(12, pulse.envelope.volume());

    pulse.envelope.clock();
    try testing.expectEqual(15, pulse.envelope.volume());
}
