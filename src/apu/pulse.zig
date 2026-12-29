const Envelope = @import("./envelope.zig").Envelope;
const Timer = @import("./timer.zig").Timer;
const Sequence = @import("./timer.zig").Sequence;
const LengthCounter = @import("./length_counter.zig").LengthCounter;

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

    pub fn transferState(self: *Sweep, stream: anytype) !void {
        try stream.values(.{ &self.enabled, &self.mode, &self.shift, &self.period, &self.counter });
    }
};

/// The values are part of the save format.
pub const SweepMode = enum(u2) {
    increase = 0,
    ones_complement = 1,
    twos_complement = 2,
};

/// Indexed by duty, then by sequencer step, in play order. `$4003` and `$4007` restart the sequencer at step 0.
const duty_sequences = [4]Sequence(8){
    .init(.{ 0, 0, 0, 0, 0, 0, 0, 1 }),
    .init(.{ 0, 0, 0, 0, 0, 0, 1, 1 }),
    .init(.{ 0, 0, 0, 0, 1, 1, 1, 1 }),
    .init(.{ 1, 1, 1, 1, 1, 1, 0, 0 }),
};

timer: Timer = .{},
period: u16 = 0,
envelope: Envelope = .{},
sweep: Sweep = .{},
length_counter: LengthCounter = .{},
duty: Duty = .one_eighth,
sequencer_step: u3 = 0,

const Self = @This();

pub fn transferState(self: *Self, stream: anytype) !void {
    try stream.values(.{
        &self.timer,
        &self.period,
        &self.envelope,
        &self.sweep,
        &self.length_counter,
        &self.duty,
        &self.sequencer_step,
    });
}

pub fn writeControl(self: *Self, value: Control) void {
    self.envelope.control = value.envelope;
    self.length_counter.halted = value.envelope.loop;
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
    self.length_counter.load(value.length_index);
    self.sequencer_step = 0;
    self.envelope.restart();
}

pub fn setEnabled(self: *Self, enabled: bool) void {
    self.length_counter.setEnabled(enabled);
}

/// Runs `cycles` CPU cycles and returns the sum of the output level over them.
pub fn advance(self: *Self, cycles: u32) u32 {
    // The timer clocks every second CPU cycle and steps the sequencer every `period + 1` clocks.
    const period_cycles = 2 * (@as(u32, self.period) + 1);
    const span = self.timer.advance(cycles, period_cycles);
    defer self.sequencer_step +%= @truncate(span.steps);
    if (self.isMuted()) return 0;
    return self.envelope.volume() * duty_sequences[@backingInt(self.duty)].spanSum(self.sequencer_step, span, period_cycles);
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

fn isMuted(self: *const Self) bool {
    return !self.length_counter.isActive() or self.period < 8 or self.period > 0x07FF;
}

pub fn getSample(self: *const Self) u8 {
    if (self.isMuted()) return 0;
    return self.envelope.volume() * duty_sequences[@backingInt(self.duty)].levels[self.sequencer_step];
}

const testing = @import("std").testing;

const started_tone_period = 8;

fn startedTone(duty: Duty) Self {
    var pulse: Self = .{};
    pulse.setEnabled(true);
    pulse.writeControl(.{ .envelope = .{ .volume_or_period = 15, .constant_volume = true }, .duty = duty });
    pulse.writeTimerLow(started_tone_period);
    pulse.writeTimerHigh(.{ .period_high = 0, .length_index = 1 });
    // The timer starts one cycle from a step, so this aligns later steps on `started_tone_step_cycles`.
    _ = pulse.advance(1);
    return pulse;
}

const started_tone_step_cycles = 2 * (started_tone_period + 1);
const started_tone_wave_cycles = 8 * started_tone_step_cycles;

fn advanceSteps(pulse: *Self, steps: u32) void {
    _ = pulse.advance(steps * started_tone_step_cycles);
}

fn expectSameWaveform(expected: *Self, actual: *Self) !void {
    for (0..128) |_| {
        _ = expected.advance(1);
        _ = actual.advance(1);
        try testing.expectEqual(expected.getSample(), actual.getSample());
    }
}

test "a pulse tone steps every 2 × (period + 1) CPU cycles" {
    var pulse = startedTone(.one_half);
    var steps: u32 = 0;
    for (0..10 * started_tone_step_cycles) |cycle| {
        const before = pulse.sequencer_step;
        _ = pulse.advance(1);
        if (pulse.sequencer_step != before) {
            steps += 1;
            try testing.expectEqual(0, (cycle + 1) % started_tone_step_cycles);
        }
    }
    try testing.expectEqual(10, steps);
}

test "a pulse tone of known period makes two waveform transitions per wave" {
    const wave_count = 10;
    for ([_]Duty{ .one_eighth, .one_quarter, .one_half, .three_quarter }) |duty| {
        var pulse = startedTone(duty);
        var transitions: usize = 0;
        var previous_level = pulse.getSample();
        for (0..wave_count * started_tone_wave_cycles) |_| {
            _ = pulse.advance(1);
            if (pulse.getSample() != previous_level) transitions += 1;
            previous_level = pulse.getSample();
        }
        try testing.expectEqual(2 * wave_count, transitions);
    }
}

test "a pulse tone advanced in uneven batches sums its exact high time" {
    const wave_count = 10;
    const high_steps_per_wave = [_]u32{ 1, 2, 4, 6 };
    for ([_]Duty{ .one_eighth, .one_quarter, .one_half, .three_quarter }, high_steps_per_wave) |duty, high_steps| {
        var pulse = startedTone(duty);
        var level_sum: u32 = 0;
        var remaining_cycles: u32 = wave_count * started_tone_wave_cycles;
        while (remaining_cycles > 0) {
            const batch_cycles = @min(remaining_cycles, 37);
            level_sum += pulse.advance(batch_cycles);
            remaining_cycles -= batch_cycles;
        }
        try testing.expectEqual(15 * wave_count * high_steps * started_tone_step_cycles, level_sum);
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
    pulse.setEnabled(true);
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
    pulse.setEnabled(true);
    pulse.writeControl(decaying_control);
    pulse.writeTimerHigh(.{ .period_high = 0, .length_index = 1 });
    for (0..4) |_| pulse.envelope.clock();

    pulse.writeTimerHigh(.{ .period_high = 0, .length_index = 1 });
    try testing.expectEqual(12, pulse.envelope.volume());

    pulse.envelope.clock();
    try testing.expectEqual(15, pulse.envelope.volume());
}
