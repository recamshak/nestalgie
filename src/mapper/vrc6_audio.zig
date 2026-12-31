//! https://www.nesdev.org/wiki/VRC6_audio
const std = @import("std");
const Timer = @import("../apu/timer.zig").Timer;
const Sequence = @import("../apu/timer.zig").Sequence;

/// `$9003`.
const FrequencyControl = packed struct(u8) {
    halted: bool = false,
    divide_periods_by_16: bool = false,
    /// Takes precedence over `divide_periods_by_16`.
    divide_periods_by_256: bool = false,
    _pad: u5 = 0,

    fn periodShift(self: FrequencyControl) u4 {
        if (self.divide_periods_by_256) return 8;
        return if (self.divide_periods_by_16) 4 else 0;
    }
};

pub const Vrc6Audio = struct {
    frequency_control: FrequencyControl = .{},
    pulse1: Pulse = .{},
    pulse2: Pulse = .{},
    sawtooth: Sawtooth = .{},

    pub fn transferState(self: *Vrc6Audio, stream: anytype) !void {
        try stream.fields(self, .{ .frequency_control, .pulse1, .pulse2, .sawtooth });
    }

    /// `register` is one of $9000-$9003, $A000-$A002 and $B000-$B002.
    pub fn writeRegister(self: *Vrc6Audio, register: u16, value: u8) void {
        switch (register) {
            0x9000 => self.pulse1.control = @bitCast(value),
            0x9001 => self.pulse1.divider.writePeriodLow(value),
            0x9002 => self.pulse1.writePeriodHigh(@bitCast(value)),
            0x9003 => self.frequency_control = @bitCast(value),
            0xA000 => self.pulse2.control = @bitCast(value),
            0xA001 => self.pulse2.divider.writePeriodLow(value),
            0xA002 => self.pulse2.writePeriodHigh(@bitCast(value)),
            0xB000 => self.sawtooth.accumulator_rate = @truncate(value),
            0xB001 => self.sawtooth.divider.writePeriodLow(value),
            0xB002 => self.sawtooth.writePeriodHigh(@bitCast(value)),
            else => unreachable,
        }
    }

    /// Sum of the output levels of the channels, up to 61.
    pub fn level(self: *const Vrc6Audio) u32 {
        return self.pulse1.level() + self.pulse2.level() + self.sawtooth.level();
    }

    /// Runs `cycles` CPU cycles and returns the sum of `level` over them.
    /// Out of line to keep the APU small for the games of other mappers.
    pub noinline fn advance(self: *Vrc6Audio, cycles: u32) u32 {
        if (self.frequency_control.halted) return self.level() * cycles;
        const period_shift = self.frequency_control.periodShift();
        return self.pulse1.advance(cycles, period_shift) +
            self.pulse2.advance(cycles, period_shift) +
            self.sawtooth.advance(cycles, period_shift);
    }
};

/// `$9002`, `$A002` and `$B002`.
const PeriodHigh = packed struct(u8) {
    period_high: u4,
    _pad: u3,
    enabled: bool,
};

/// Period divider of a channel. It keeps its countdown while the channel is disabled.
const Divider = struct {
    period: u12 = 0,
    enabled: bool = false,
    timer: Timer = .{},

    pub fn transferState(self: *Divider, stream: anytype) !void {
        try stream.fields(self, .{ .period, .enabled, .timer });
    }

    fn writePeriodLow(self: *Divider, value: u8) void {
        self.period = self.period & 0xF00 | value;
    }

    fn writePeriodHigh(self: *Divider, value: PeriodHigh) void {
        self.period = self.period & 0x0FF | @as(u12, value.period_high) << 8;
        self.enabled = value.enabled;
    }

    fn stepCycles(self: *const Divider, period_shift: u4) u32 {
        return @as(u32, self.period >> period_shift) + 1;
    }
};

const Pulse = struct {
    /// `$9000` and `$A000`.
    const Control = packed struct(u8) {
        volume: u4 = 0,
        /// The output is high for `duty + 1` of the 16 steps.
        duty: u3 = 0,
        /// Keeps the output high.
        ignore_duty: bool = false,
    };

    /// Indexed by duty, then by step.
    const duty_sequences: [8]Sequence(16) = sequences: {
        var sequences: [8]Sequence(16) = undefined;
        for (&sequences, 0..) |*sequence, duty| {
            var levels: [16]u8 = @splat(0);
            @memset(levels[0 .. duty + 1], 1);
            sequence.* = .init(levels);
        }
        break :sequences sequences;
    };

    control: Control = .{},
    divider: Divider = .{},
    step: u4 = 0,

    pub fn transferState(self: *Pulse, stream: anytype) !void {
        try stream.fields(self, .{ .control, .divider, .step });
    }

    fn writePeriodHigh(self: *Pulse, value: PeriodHigh) void {
        self.divider.writePeriodHigh(value);
        if (!value.enabled) self.step = 0;
    }

    pub fn level(self: *const Pulse) u32 {
        if (!self.divider.enabled) return 0;
        if (self.control.ignore_duty) return self.control.volume;
        return @as(u32, self.control.volume) * duty_sequences[self.control.duty].levels[self.step];
    }

    fn advance(self: *Pulse, cycles: u32, period_shift: u4) u32 {
        if (!self.divider.enabled) return 0;
        const step_cycles = self.divider.stepCycles(period_shift);
        const span = self.divider.timer.advance(cycles, step_cycles);
        defer self.step +%= @truncate(span.steps);
        if (self.control.ignore_duty) return self.control.volume * cycles;
        return self.control.volume * duty_sequences[self.control.duty].spanSum(self.step, span, step_cycles);
    }
};

const Sawtooth = struct {
    const step_count = 14;

    /// `$B000`.
    accumulator_rate: u6 = 0,
    divider: Divider = .{},
    accumulator: u8 = 0,
    step: u4 = 0,

    pub fn transferState(self: *Sawtooth, stream: anytype) !void {
        try stream.fields(self, .{ .accumulator_rate, .divider, .accumulator, .step });
        try stream.require(self.step < step_count);
    }

    fn writePeriodHigh(self: *Sawtooth, value: PeriodHigh) void {
        self.divider.writePeriodHigh(value);
        if (!value.enabled) {
            self.accumulator = 0;
            self.step = 0;
        }
    }

    /// Clearing the enable bit clears the accumulator, so a disabled channel is silent.
    pub fn level(self: *const Sawtooth) u32 {
        return self.accumulator >> 3;
    }

    /// Visits every step, because the rate can change between two of them.
    fn advance(self: *Sawtooth, cycles: u32, period_shift: u4) u32 {
        if (!self.divider.enabled) return 0;
        const step_cycles = self.divider.stepCycles(period_shift);
        const span = self.divider.timer.advance(cycles, step_cycles);
        var level_sum = self.level() * span.cycles_before_first_step;
        if (span.steps == 0) return level_sum;
        for (1..span.steps) |_| {
            self.takeStep();
            level_sum += self.level() * step_cycles;
        }
        self.takeStep();
        return level_sum + self.level() * span.cycles_after_last_step;
    }

    fn takeStep(self: *Sawtooth) void {
        self.step = (self.step + 1) % step_count;
        if (self.step == 0) {
            self.accumulator = 0;
        } else if (self.step % 2 == 0) {
            self.accumulator +%= self.accumulator_rate;
        }
    }
};

const testing = std.testing;
const Encoder = @import("../state_stream.zig").Encoder;
const Decoder = @import("../state_stream.zig").Decoder;

const RegisterWrite = struct { u16, u8 };

fn startedAudio(writes: []const RegisterWrite) Vrc6Audio {
    var audio: Vrc6Audio = .{};
    writeRegisters(&audio, writes);
    return audio;
}

fn writeRegisters(audio: *Vrc6Audio, writes: []const RegisterWrite) void {
    for (writes) |write| audio.writeRegister(write[0], write[1]);
}

/// Each level has to last exactly `step_cycles` CPU cycles. The divider must be one cycle from a step, as at power-on.
fn expectSteps(expected_levels: []const u32, step_cycles: u32, audio: *Vrc6Audio) !void {
    for (expected_levels) |expected| {
        for (0..step_cycles) |_| {
            try testing.expectEqual(expected, audio.advance(1));
            try testing.expectEqual(expected, audio.level());
        }
    }
}

test "a pulse is high for duty + 1 of 16 steps, each of which takes period + 1 CPU cycles" {
    for ([_]u16{ 0x9000, 0xA000 }) |base| {
        for (0..8) |duty| {
            const control: u8 = @intCast(duty << 4 | 13);
            var audio = startedAudio(&.{ .{ base, control }, .{ base + 1, 0x02 }, .{ base + 2, 0x81 } });
            var one_wave: [16]u32 = @splat(0);
            @memset(one_wave[0 .. duty + 1], 13);
            // The first step leaves step 0.
            try expectSteps(one_wave[1..], 0x102 + 1, &audio);
            try expectSteps(&(one_wave ++ one_wave), 0x102 + 1, &audio);
        }
    }
}

test "bit 7 of the control register keeps a pulse at its volume, and its phase goes on" {
    var audio = startedAudio(&.{ .{ 0x9000, 0x8B }, .{ 0x9001, 9 }, .{ 0x9002, 0x80 } });
    try expectSteps(&@as([15]u32, @splat(11)), 10, &audio);
    audio.writeRegister(0x9000, 0x0B);
    try expectSteps(&.{ 11, 0, 0 }, 10, &audio);
}

test "the sawtooth adds its rate on every second step and is cleared every 14 steps" {
    // The upper 5 bits of 0, 42, 84, 126, 168, 210 and 252.
    const one_wave = [_]u32{ 0, 0, 5, 5, 10, 10, 15, 15, 21, 21, 26, 26, 31, 31 };
    var audio = startedAudio(&.{ .{ 0xB000, 0xC0 | 42 }, .{ 0xB001, 0x02 }, .{ 0xB002, 0x81 } });
    try expectSteps(one_wave[1..], 0x102 + 1, &audio);
    try expectSteps(&(one_wave ++ one_wave), 0x102 + 1, &audio);
}

test "the accumulator of the sawtooth wraps around" {
    // The upper 5 bits of 0, 63, 126, 189, 252, 315 - 256 and 378 - 256.
    const one_wave = [_]u32{ 0, 0, 7, 7, 15, 15, 23, 23, 31, 31, 7, 7, 15, 15 };
    var audio = startedAudio(&.{ .{ 0xB000, 63 }, .{ 0xB002, 0x80 } });
    try expectSteps(one_wave[1..], 1, &audio);
    try expectSteps(&one_wave, 1, &audio);
}

test "bit 0 of $9003 holds the levels and phases of all channels until it is cleared" {
    var audio = startedAudio(&.{
        .{ 0x9000, 0x0F }, .{ 0x9002, 0x80 },
        .{ 0xA000, 0x7E }, .{ 0xA002, 0x80 },
        .{ 0xB000, 32 },   .{ 0xB002, 0x80 },
    });
    const levels_after_two_steps = 14 + 32 / 8;
    try expectSteps(&.{ 14, levels_after_two_steps }, 1, &audio);
    audio.writeRegister(0x9003, 0x01);
    try testing.expectEqual(1000 * levels_after_two_steps, audio.advance(1000));
    audio.writeRegister(0x9003, 0x00);
    try expectSteps(&.{ levels_after_two_steps, 14 + 64 / 8 }, 1, &audio);
}

test "$9003 divides the periods of all channels by 16 or 256" {
    const cases = [_]struct { control: u8, step_cycles: u32 }{
        .{ .control = 0x02, .step_cycles = 0xABC / 16 + 1 },
        .{ .control = 0x04, .step_cycles = 0xABC / 256 + 1 },
        .{ .control = 0x06, .step_cycles = 0xABC / 256 + 1 },
    };
    for (cases) |case| {
        for ([_]u16{ 0x9000, 0xA000 }) |base| {
            var audio = startedAudio(&.{ .{ 0x9003, case.control }, .{ base, 0x1F }, .{ base + 1, 0xBC }, .{ base + 2, 0x8A } });
            try expectSteps(&.{ 15, 0, 0 }, case.step_cycles, &audio);
        }
        var audio = startedAudio(&.{ .{ 0x9003, case.control }, .{ 0xB000, 8 }, .{ 0xB001, 0xBC }, .{ 0xB002, 0x8A } });
        try expectSteps(&.{ 0, 1, 1, 2, 2 }, case.step_cycles, &audio);
    }
}

test "clearing the enable bit silences a channel and resets its phase, but not its period divider" {
    const step_cycles = 100;
    const cases = [_]struct { base: u16, control: u8, step_0: u32, step_1: u32, step_2: u32 }{
        .{ .base = 0x9000, .control = 0x0F, .step_0 = 15, .step_1 = 0, .step_2 = 0 },
        .{ .base = 0xA000, .control = 0x1F, .step_0 = 15, .step_1 = 15, .step_2 = 0 },
        .{ .base = 0xB000, .control = 40, .step_0 = 0, .step_1 = 0, .step_2 = 5 },
    };
    for (cases) |case| {
        var audio = startedAudio(&.{ .{ case.base, case.control }, .{ case.base + 1, step_cycles - 1 }, .{ case.base + 2, 0x80 } });
        // Leaves 70 cycles until step 6.
        _ = audio.advance(4 * step_cycles + 30);
        audio.writeRegister(case.base + 2, 0x00);
        try testing.expectEqual(0, audio.level());
        try testing.expectEqual(0, audio.advance(1000));

        audio.writeRegister(case.base + 2, 0x80);
        try testing.expectEqual(case.step_0, audio.level());
        try expectSteps(&.{case.step_0}, 70, &audio);
        try expectSteps(&.{ case.step_1, case.step_2 }, step_cycles, &audio);
    }
}

test "a batch sums the same levels as single cycles for any batch size" {
    for ([_]u8{ 0x00, 0x04 }) |frequency_control| {
        for ([_]u32{ 1, 2, 7, 41, 82, 1000 }) |batch_cycles| {
            var batched = startedAudio(&.{
                .{ 0x9000, 0x35 },              .{ 0x9001, 17 },  .{ 0x9002, 0x80 },
                .{ 0xA000, 0x6A },              .{ 0xA001, 200 }, .{ 0xA002, 0x81 },
                .{ 0xB000, 50 },                .{ 0xB001, 5 },   .{ 0xB002, 0x80 },
                .{ 0x9003, frequency_control },
            });
            var single = batched;
            for (0..50) |_| {
                var single_sum: u32 = 0;
                for (0..batch_cycles) |_| single_sum += single.advance(1);
                try testing.expectEqual(single_sum, batched.advance(batch_cycles));
                try testing.expectEqualDeep(single, batched);
            }
        }
    }
}

test "a sawtooth past its last step is rejected as damaged" {
    var bytes: [32]u8 = undefined;
    var encoder: Encoder = .{ .bytes = &bytes };
    var saved: Sawtooth = .{ .step = Sawtooth.step_count - 1 };
    try saved.transferState(&encoder);

    var restored: Sawtooth = .{};
    var intact: Decoder = .{ .bytes = &bytes };
    try restored.transferState(&intact);
    try testing.expectEqualDeep(saved, restored);

    bytes[encoder.position - 1] += 1;
    var damaged: Decoder = .{ .bytes = &bytes };
    try testing.expectError(error.Damaged, restored.transferState(&damaged));
}
