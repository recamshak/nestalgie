const std = @import("std");
const Pulse = @import("./apu/pulse.zig");
const Triangle = @import("./apu/triangle.zig");
const Envelope = @import("./apu/envelope.zig").Envelope;
const length_counter_loads = @import("./apu/length_counter.zig").loads;
const Noise = @import("./apu/noise.zig");
const Dmc = @import("./apu/dmc.zig").Dmc;

const FrameCtrlPayload = packed struct(u8) {
    _padding: u6 = 0,
    disable_frame_interrupt: bool = false,
    sequencer_mode: SequencerMode,
};

const NoiseModeAndPeriodPayload = packed struct(u8) {
    period: u4,
    _padding: u3,
    mode: u1,
};

const NoiseLengthPayload = packed struct(u8) {
    _padding: u3,
    length_index: u5,
};

const NoiseControl = packed struct(u8) {
    envelope: Envelope.Control,
    _padding: u2,
};

const StatusPayload = packed struct(u8) {
    enable_pulse1: bool = false,
    enable_pulse2: bool = false,
    enable_triangle: bool = false,
    enable_noise: bool = false,
    enable_dmc: bool = false,
    _pad: u1 = 0,
    frame_interrupt: bool = false,
    dmc_interrupt: bool = false,
};

const SequencerMode = enum(u1) {
    FourSteps = 0,
    FiveSteps = 1,
};

const cpu_clock_hz: u32 = 1_789_773;

/// The frontend's audio sample rate and the first buffer the APU fills.
pub const AudioOutput = struct {
    sample_rate: u32,
    buffer: []i16,
};

/// Scale of the mixer tables. The unscaled `pulse_table[30] + tnd_table[202]` is about 1.0.
const mixer_full_scale = 32767.0;

/// Builds a nonlinear mixer table `numerator / (divisor / n + 100)` from https://www.nesdev.org/wiki/APU_Mixer
fn mixerTable(comptime len: usize, comptime numerator: f64, comptime divisor: f64) [len]i32 {
    @setEvalBranchQuota(10_000);
    var table: [len]i32 = undefined;
    table[0] = 0;
    for (table[1..], 1..) |*entry, n| {
        entry.* = @intFromFloat(@round(mixer_full_scale * numerator / (divisor / @as(f64, n) + 100.0)));
    }
    return table;
}

/// Indexed by `pulse1 + pulse2`.
const pulse_table = mixerTable(31, 95.52, 8128.0);
/// Indexed by `3 * triangle + 2 * noise + dmc`.
const tnd_table = mixerTable(203, 163.67, 24329.0);

const mixer_index_fraction_bits = 8;
/// Longest sample window for which `interpolate` stays within `u32`.
const max_sample_window_cycles = std.math.maxInt(u32) / (tnd_table.len << mixer_index_fraction_bits);

/// Looks up the mixer table at the average index over a sample window, interpolating between entries.
fn interpolate(table: []const i32, index_sum: u32, window_cycles: u32) i32 {
    const index = (index_sum << mixer_index_fraction_bits) / window_cycles;
    const whole = index >> mixer_index_fraction_bits;
    const fraction: i32 = @intCast(index & ((1 << mixer_index_fraction_bits) - 1));
    if (fraction == 0) return table[whole];
    return table[whole] + ((table[whole + 1] - table[whole]) * fraction >> mixer_index_fraction_bits);
}

fn tndIndex(triangle: u32, noise: u32) u32 {
    return 3 * triangle + 2 * noise;
}

fn mix(pulse_index_sum: u32, tnd_index_sum: u32, window_cycles: u32) i32 {
    return interpolate(&pulse_table, pulse_index_sum, window_cycles) + interpolate(&tnd_table, tnd_index_sum, window_cycles);
}

/// Integer one-pole high-pass filter that removes the mixer's DC offset.
const DcBlocker = struct {
    const fraction_bits = 8;
    /// The pole is at `1 - 2^-decay_shift`, a cutoff of `sample_rate / 1608` (27 Hz at 44.1 kHz).
    const decay_shift = 8;

    previous_input: i32,
    /// Output with `fraction_bits` extra bits of precision.
    output: i32 = 0,

    fn filter(self: *DcBlocker, input: i32) i16 {
        self.output += ((input - self.previous_input) << fraction_bits) - (self.output >> decay_shift);
        self.previous_input = input;
        return @intCast(std.math.clamp(self.output >> fraction_bits, std.math.minInt(i16), std.math.maxInt(i16)));
    }
};

/// Values of `sequence_tick` at which the frame sequencer steps.
const sequencer_step_ticks = [_]u16{ 7457, 14915, 22372, 29830, 37287 };

/// Runs lazily. `catchUp` advances every channel in one batch up to the next sample, frame sequencer step or register write.
pub fn APU(comptime Cpu: type, comptime Bus: type, comptime Frontend: type) type {
    return struct {
        const Self = @This();

        // Stores the number of CPU cycles elapsed in the current sequencer frame.
        // One frame runs for 29'830 or 37'287 CPU cycles for 4-step and 5-step sequence respectively.
        sequence_tick: u16 = 0,

        sequencer_mode: SequencerMode = .FourSteps,
        disable_interrupt: bool = false,
        pulse1: Pulse = .{},
        pulse2: Pulse = .{},
        triangle: Triangle = .{},
        noise: Noise = .{},
        dmc: Dmc(Bus) = .{ .bus = undefined },

        cpu: *Cpu,
        frontend: *Frontend,
        /// CPU cycle the APU has run up to.
        elapsed_cycles: u64 = 0,
        /// CPU cycle of the next sample or frame sequencer step.
        next_event_cycle: u64 = 0,

        sample_rate: u32,
        /// `sample_rate × elapsed cycles - cpu_clock_hz × emitted samples` at the start of the sample window.
        sample_phase: u32 = 0,
        sample_window_cycles: u32,
        /// CPU cycle at which the current sample window ends and its sample is emitted.
        sample_window_end: u64,
        /// Sums over the current sample window of the `pulse_table` index and the `tnd_table` index.
        pulse_index_sum: u32 = 0,
        tnd_index_sum: u32 = 0,
        audio_buffer: []i16,
        audio_buffer_fill: usize = 0,
        dc_blocker: DcBlocker = .{ .previous_input = 0 },

        pub fn init(cpu: *Cpu, bus: *Bus, frontend: *Frontend, audio: AudioOutput) Self {
            std.debug.assert(audio.buffer.len > 0);
            std.debug.assert(audio.sample_rate > 0 and audio.sample_rate < cpu_clock_hz);
            const first_window_cycles = std.math.divCeil(u32, cpu_clock_hz, audio.sample_rate) catch unreachable;
            std.debug.assert(first_window_cycles <= max_sample_window_cycles);
            var self: Self = .{
                .cpu = cpu,
                .frontend = frontend,
                .dmc = .{ .bus = bus },
                .sample_rate = audio.sample_rate,
                .sample_window_cycles = first_window_cycles,
                .sample_window_end = first_window_cycles,
                .audio_buffer = audio.buffer,
            };
            self.scheduleNextEvent();
            // Priming the filter with the power-up level keeps a silent APU at exactly 0.
            const pulse_index = self.pulse1.getSample() + self.pulse2.getSample();
            const tnd_index = tndIndex(self.triangle.getSample(), self.noise.getSample());
            self.dc_blocker.previous_input = mix(pulse_index, tnd_index, 1);
            return self;
        }

        /// Runs the APU up to `cycle` if a sample or a frame sequencer step is due by then.
        pub inline fn catchUpIfDue(self: *Self, cycle: u64) void {
            if (cycle >= self.next_event_cycle) self.catchUp(cycle);
        }

        /// Runs the APU up to `cycle`.
        pub fn catchUp(self: *Self, cycle: u64) void {
            while (self.elapsed_cycles < cycle) {
                const batch_end = @min(cycle, self.next_event_cycle);
                self.advanceChannels(@intCast(batch_end - self.elapsed_cycles));
                if (self.elapsed_cycles == self.sample_window_end) self.emitSample();
                self.clockSequencer();
                self.scheduleNextEvent();
            }
        }

        /// Applies a CPU write to an APU register at CPU cycle `cycle`.
        pub fn writeRegister(self: *Self, cycle: u64, address: u16, value: u8) void {
            self.catchUp(cycle);
            switch (address) {
                0x4000 => self.pulse1.writeControl(@bitCast(value)),
                0x4001 => self.pulse1.writeSweep(@bitCast(value), .ones_complement),
                0x4002 => self.pulse1.writeTimerLow(value),
                0x4003 => self.pulse1.writeTimerHigh(@bitCast(value)),
                0x4004 => self.pulse2.writeControl(@bitCast(value)),
                0x4005 => self.pulse2.writeSweep(@bitCast(value), .twos_complement),
                0x4006 => self.pulse2.writeTimerLow(value),
                0x4007 => self.pulse2.writeTimerHigh(@bitCast(value)),
                0x4008 => self.writeTriangleControl(value),
                0x400A => self.writeTriangleTimerLow(value),
                0x400B => self.writeTriangleTimerHigh(value),
                0x400C => self.noise.envelope.control = @as(NoiseControl, @bitCast(value)).envelope,
                0x400E => self.writeNoisePeriod(@bitCast(value)),
                0x400F => self.writeNoiseLength(@bitCast(value)),
                0x4015 => self.writeStatus(@bitCast(value)),
                else => {},
            }
        }

        fn writeTriangleControl(self: *Self, value: u8) void {
            self.triangle.control_flag = (value & 0x80) != 0;
            self.triangle.linear_counter_reload_value = @truncate(value & 0x7F);
        }

        fn writeTriangleTimerLow(self: *Self, value: u8) void {
            self.triangle.timer_period = (self.triangle.timer_period & 0x700) | @as(u11, value);
        }

        fn writeTriangleTimerHigh(self: *Self, value: u8) void {
            const timer_high: u11 = @as(u11, value & 0x07) << 8;
            self.triangle.timer_period = (self.triangle.timer_period & 0x0FF) | timer_high;

            if (self.triangle.enabled) {
                const length_index: u5 = @truncate(value >> 3);
                self.triangle.length_counter = length_counter_loads[length_index];
            }

            self.triangle.linear_counter_reload_flag = true;
        }

        fn writeNoisePeriod(self: *Self, value: NoiseModeAndPeriodPayload) void {
            self.noise.mode = value.mode;
            self.noise.period = Noise.period_table[value.period];
        }

        fn writeNoiseLength(self: *Self, value: NoiseLengthPayload) void {
            if (self.noise.enabled) {
                self.noise.length_counter = length_counter_loads[value.length_index];
            }
            self.noise.envelope.restart();
        }

        fn writeStatus(self: *Self, value: StatusPayload) void {
            self.pulse1.length_counter_halt = !value.enable_pulse1;
            if (!value.enable_pulse1) self.pulse1.length_counter = 0;
            self.pulse2.length_counter_halt = !value.enable_pulse2;
            if (!value.enable_pulse2) self.pulse2.length_counter = 0;
            self.triangle.setEnabled(value.enable_triangle);
            self.noise.enabled = value.enable_noise;
            if (!value.enable_noise) self.noise.length_counter = 0;
        }

        // 0x4017
        pub fn write_frame_ctrl(self: *Self, value: FrameCtrlPayload) void {
            self.sequencer_mode = value.sequencer_mode;
            self.disable_interrupt = value.disable_frame_interrupt;
        }

        fn clockEnvelopes(self: *Self) void {
            self.pulse1.envelope.clock();
            self.pulse2.envelope.clock();
            self.noise.envelope.clock();
        }

        fn clockLengthCountersAndSweeps(self: *Self) void {
            self.pulse1.clockLengthCounter();
            self.pulse2.clockLengthCounter();
            self.pulse1.clockSweep();
            self.pulse2.clockSweep();
            self.triangle.clockLengthCounter();
            self.noise.clockLengthCounter();
        }

        fn advanceChannels(self: *Self, cycles: u32) void {
            self.pulse_index_sum += self.pulse1.advance(cycles) + self.pulse2.advance(cycles);
            self.tnd_index_sum += tndIndex(self.triangle.advance(cycles), self.noise.advance(cycles));
            self.elapsed_cycles += cycles;
            self.sequence_tick += @intCast(cycles);
        }

        fn scheduleNextEvent(self: *Self) void {
            const next_step_tick = for (sequencer_step_ticks) |tick| {
                if (tick > self.sequence_tick) break tick;
            } else unreachable;
            const next_step_cycle = self.elapsed_cycles + (next_step_tick - self.sequence_tick);
            self.next_event_cycle = @min(self.sample_window_end, next_step_cycle);
        }

        fn emitSample(self: *Self) void {
            const sample = mix(self.pulse_index_sum, self.tnd_index_sum, self.sample_window_cycles);
            self.pulse_index_sum = 0;
            self.tnd_index_sum = 0;
            self.audio_buffer[self.audio_buffer_fill] = self.dc_blocker.filter(sample);
            self.audio_buffer_fill += 1;
            if (self.audio_buffer_fill == self.audio_buffer.len) {
                self.audio_buffer = self.frontend.swapAudioBuffer(self.audio_buffer);
                self.audio_buffer_fill = 0;
                std.debug.assert(self.audio_buffer.len > 0);
            }

            // A sample is due at the first cycle where `sample_rate × cycles` reaches `cpu_clock_hz × samples`.
            self.sample_phase = self.sample_phase + self.sample_window_cycles * self.sample_rate - cpu_clock_hz;
            self.sample_window_cycles = std.math.divCeil(u32, cpu_clock_hz - self.sample_phase, self.sample_rate) catch unreachable;
            self.sample_window_end += self.sample_window_cycles;
        }

        fn clockSequencer(self: *Self) void {
            switch (self.sequence_tick) {
                // step 1
                sequencer_step_ticks[0] => {
                    self.clockEnvelopes();
                    self.triangle.clockLinearCounter();
                    if (self.sequencer_mode == .FiveSteps) {
                        self.clockLengthCountersAndSweeps();
                    }
                },
                // step 2
                sequencer_step_ticks[1] => {
                    self.clockEnvelopes();
                    self.triangle.clockLinearCounter();
                    if (self.sequencer_mode == .FourSteps) {
                        self.clockLengthCountersAndSweeps();
                    }
                },
                // step 3
                sequencer_step_ticks[2] => {
                    self.clockEnvelopes();
                    self.triangle.clockLinearCounter();
                    if (self.sequencer_mode == .FiveSteps) {
                        self.clockLengthCountersAndSweeps();
                    }
                },
                // step 4
                sequencer_step_ticks[3] => {
                    self.clockEnvelopes();
                    self.triangle.clockLinearCounter();
                    if (self.sequencer_mode == .FourSteps) {
                        self.clockLengthCountersAndSweeps();
                        if (!self.disable_interrupt) {
                            self.cpu.set_irq(1);
                        }
                        self.sequence_tick = 0;
                    }
                },
                // step 5
                sequencer_step_ticks[4] => self.sequence_tick = 0,
                else => {},
            }
        }
    };
}

const test_harness = @import("./test_harness.zig");
const buildRom = test_harness.buildRom;
const HeadlessNes = test_harness.HeadlessNes;

test "the sample count follows the sample rate exactly for any buffer size" {
    const rom = buildRom(0, 1, &.{
        0xA9, 0x08, 0x8D, 0x01, 0x20, // LDA #$08; STA $2001
        0x4C, 0x05, 0xC1, // JMP *
    });
    const frame_count = 10;
    for ([_]u32{ 22_050, 32_000, 44_100, 48_000 }) |sample_rate| {
        for ([_]usize{ 1, 7, 256, 735, 1000, 2048 }) |buffer_len| {
            var system: HeadlessNes = undefined;
            try system.initWithAudio(&rom, .{ .sample_rate = sample_rate, .buffer_len = buffer_len });
            for (0..frame_count) |_| system.nes.run_one_frame(.draw);
            system.nes.apu.catchUp(system.nes.total_cpu_cycles);

            const expected = sample_rate * system.nes.total_cpu_cycles / cpu_clock_hz;
            try std.testing.expectEqual(expected, system.producedSampleCount());
        }
    }
}

test "a silent APU produces all-zero samples" {
    var system: HeadlessNes = undefined;
    try initIdleSystem(&system);
    for (0..10) |_| system.nes.run_one_frame(.draw);

    const samples = system.frontend.handed_over_samples;
    try std.testing.expect(samples.count > 0);
    try std.testing.expectEqual(0, samples.min);
    try std.testing.expectEqual(0, samples.max);
}

test "a steady pulse tone averages close to 0" {
    const rom = buildRom(0, 1, &.{
        0xA9, 0x01, 0x8D, 0x15, 0x40, // LDA #$01; STA $4015
        0xA9, 0xBF, 0x8D, 0x00, 0x40, // LDA #$BF; STA $4000 (50% duty, constant volume 15)
        0xA9, 0xFD, 0x8D, 0x02, 0x40, // LDA #$FD; STA $4002
        0xA9, 0x08, 0x8D, 0x03, 0x40, // LDA #$08; STA $4003
        0x4C, 0x14, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    for (0..60) |_| system.nes.run_one_frame(.draw);

    const samples = system.frontend.handed_over_samples;
    const peak_to_peak = @as(i64, samples.max) - samples.min;
    const average = @divTrunc(samples.sum, @as(i64, @intCast(samples.count)));
    try std.testing.expect(peak_to_peak > 4000);
    try std.testing.expect(@abs(average) * 100 < peak_to_peak);
}

const idle_rom = buildRom(0, 1, &.{
    0x4C, 0x00, 0xC1, // JMP *
});

fn initIdleSystem(system: *HeadlessNes) !void {
    try system.init(&idle_rom);
}

/// Starts pulse 1 on a constant volume 15 tone with period $7FF, whose output stays high for its first five steps.
fn startHighPulse(apu: anytype, cycle: u64) void {
    apu.writeRegister(cycle, 0x4015, 0x01);
    apu.writeRegister(cycle, 0x4000, 0xDF); // 75% duty, constant volume 15
    apu.writeRegister(cycle, 0x4002, 0xFF);
    apu.writeRegister(cycle, 0x4003, 0x0F); // period $7FF, length index 1
}

/// The default 44.1 kHz sample rate puts samples at cycles 41 and 82.
const second_sample_window_cycles = 41;

/// Silences pulse 1 at `cut_offset` cycles into the second sample window and returns that window's sample.
fn sampleWithVolumeCutAt(cut_offset: u32) !i16 {
    var system: HeadlessNes = undefined;
    try initIdleSystem(&system);
    const apu = &system.nes.apu;
    startHighPulse(apu, 0);
    apu.catchUp(apu.sample_window_end);
    const window_start = apu.elapsed_cycles;
    const window_end = apu.sample_window_end;
    try std.testing.expectEqual(second_sample_window_cycles, window_end - window_start);

    apu.writeRegister(window_start + cut_offset, 0x4000, 0xD0); // constant volume 0
    apu.catchUp(window_end);
    try std.testing.expectEqual(2, apu.audio_buffer_fill);
    return apu.audio_buffer[1];
}

test "a register write in the middle of a sample window takes effect at the cycle it was written" {
    var previous_sample = try sampleWithVolumeCutAt(0);
    for (1..second_sample_window_cycles + 1) |cut_offset| {
        const sample = try sampleWithVolumeCutAt(@intCast(cut_offset));
        try std.testing.expect(sample > previous_sample);
        previous_sample = sample;
    }
}

test "the frame sequencer clocks envelopes, length counters and the frame IRQ at fixed cycles in 4-step mode" {
    var system: HeadlessNes = undefined;
    try initIdleSystem(&system);
    const apu = &system.nes.apu;
    apu.writeRegister(0, 0x4015, 0x01);
    apu.writeRegister(0, 0x4000, 0x80); // 50% duty, decaying envelope with period 0
    apu.writeRegister(0, 0x4003, 0x08); // length index 1 loads 254

    const Clocks = struct { cycle: u64, decay_level: u4, length_counter: u8, irq: u1 };
    const expected_after_each_step = [_]Clocks{
        .{ .cycle = 7457, .decay_level = 15, .length_counter = 254, .irq = 0 },
        .{ .cycle = 14915, .decay_level = 14, .length_counter = 253, .irq = 0 },
        .{ .cycle = 22372, .decay_level = 13, .length_counter = 253, .irq = 0 },
        .{ .cycle = 29830, .decay_level = 12, .length_counter = 252, .irq = 1 },
        .{ .cycle = 29830 + 7457, .decay_level = 11, .length_counter = 252, .irq = 1 },
        .{ .cycle = 29830 + 14915, .decay_level = 10, .length_counter = 251, .irq = 1 },
    };
    var before: Clocks = .{ .cycle = 0, .decay_level = 0, .length_counter = 254, .irq = 0 };
    for (expected_after_each_step) |after| {
        apu.catchUp(after.cycle - 1);
        try std.testing.expectEqual(before.decay_level, apu.pulse1.envelope.volume());
        try std.testing.expectEqual(before.length_counter, apu.pulse1.length_counter);
        try std.testing.expectEqual(before.irq, system.nes.cpu.irq);

        apu.catchUp(after.cycle);
        try std.testing.expectEqual(after.decay_level, apu.pulse1.envelope.volume());
        try std.testing.expectEqual(after.length_counter, apu.pulse1.length_counter);
        try std.testing.expectEqual(after.irq, system.nes.cpu.irq);
        before = after;
    }
}

test "the frame IRQ is raised by the instruction that runs past its cycle" {
    var system: HeadlessNes = undefined;
    try initIdleSystem(&system);
    while (system.nes.total_cpu_cycles < 29830) {
        try std.testing.expectEqual(0, system.nes.cpu.irq);
        _ = system.nes.stepCpu();
    }
    try std.testing.expectEqual(1, system.nes.cpu.irq);
}
