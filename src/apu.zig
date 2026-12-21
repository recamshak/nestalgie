const std = @import("std");
const Pulse = @import("./apu/pulse.zig");
const Triangle = @import("./apu/triangle.zig");
const Envelope = @import("./apu/envelope.zig");
const Noise = @import("./apu/noise.zig");
const Dmc = @import("./apu/dmc.zig").Dmc;

const EnvelopePayload = packed struct(u6) {
    // if disabled is true then this is the volume, otherwise it's the period
    period_or_volume: u4 = 0,
    disabled: bool = false,
    loop: bool = false,
};

const PulseCtrlPayload = packed struct(u8) {
    envelope: EnvelopePayload = .{},
    duty: Pulse.Duty = .one_eighth,
};

pub const SweepPayload = packed struct(u8) {
    shift: u3 = 0,
    negate: bool = false,
    period: u3 = 0,
    enabled: bool = false,
};

const FrameCtrlPayload = packed struct(u8) {
    _padding: u6 = 0,
    disable_frame_interrupt: bool = false,
    sequencer_mode: SequencerMode,
};

const LengthAndTimerHi = packed struct(u8) {
    timer_hi: u3,
    length_index: u5,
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

const NoiseEnveleopPayload = packed struct(u8) {
    envelope: EnvelopePayload,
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

const length_counters = [32]u8{
    0x0A, 0xFE,
    0x14, 0x02,
    0x28, 0x04,
    0x50, 0x06,
    0xA0, 0x08,
    0x3C, 0x0A,
    0x0E, 0x0C,
    0x1A, 0x0E,
    0x0C, 0x10,
    0x18, 0x12,
    0x30, 0x14,
    0x60, 0x16,
    0xC0, 0x18,
    0x48, 0x1A,
    0x10, 0x1C,
    0x20, 0x1E,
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
        elapsed_cycles: u64 = 0,

        sample_rate: u32,
        /// Sum of `sample_rate` per CPU cycle, less `cpu_clock_hz` per emitted sample.
        sample_phase: u32 = 0,
        audio_buffer: []i16,
        audio_buffer_fill: usize = 0,
        dc_blocker: DcBlocker = .{ .previous_input = 0 },

        pub fn init(cpu: *Cpu, bus: *Bus, frontend: *Frontend, audio: AudioOutput) Self {
            std.debug.assert(audio.buffer.len > 0);
            std.debug.assert(audio.sample_rate > 0 and audio.sample_rate < cpu_clock_hz);
            var self: Self = .{
                .cpu = cpu,
                .frontend = frontend,
                .dmc = .{ .bus = bus },
                .sample_rate = audio.sample_rate,
                .audio_buffer = audio.buffer,
            };
            // Priming the filter with the power-up level keeps a silent APU at exactly 0.
            self.dc_blocker.previous_input = self.mix();
            return self;
        }

        pub fn read_status(_: *Self) void {}
        pub fn write_frame_counter(_: *Self) void {}

        // 0x4000
        pub fn write_pulse1_ctrl(self: *Self, value: PulseCtrlPayload) void {
            self.pulse1.envelope = if (value.envelope.disabled)
                .{ .constant = value.envelope.period_or_volume }
            else
                .{ .decay = .{
                    .counter = value.envelope.period_or_volume,
                    .period = value.envelope.period_or_volume,
                    .repeat = value.envelope.loop,
                } };
            self.pulse1.length_counter_halt = value.envelope.loop;
            self.pulse1.setDuty(value.duty);
        }
        // 0x4001
        pub fn write_pulse1_sweep(self: *Self, value: SweepPayload) void {
            self.pulse1.sweep = .{
                .enabled = value.enabled,
                .mode = if (value.negate) .ones_complement else .increase,
                .shift = value.shift,
                .period = value.period,
                .counter = value.period,
            };
        }
        // 0x4002
        pub fn write_pulse1_timer_lo(self: *Self, value: u8) void {
            self.pulse1.period = self.pulse1.period & 0x700 | value;
        }
        // 0x4003
        pub fn write_pulse1_timer_hi(self: *Self, value: LengthAndTimerHi) void {
            self.pulse1.period = self.pulse1.period & 0x0FF | @as(u11, value.timer_hi) << 8;
            self.pulse1.length_counter = length_counters[value.length_index];
            self.pulse1.envelope.reset();
        }

        // 0x4004
        pub fn write_pulse2_ctrl(self: *Self, value: PulseCtrlPayload) void {
            self.pulse2.envelope = if (value.envelope.disabled)
                .{ .constant = value.envelope.period_or_volume }
            else
                .{ .decay = .{
                    .counter = value.envelope.period_or_volume,
                    .period = value.envelope.period_or_volume,
                    .repeat = value.envelope.loop,
                } };
            self.pulse2.length_counter_halt = value.envelope.loop;
            self.pulse2.setDuty(value.duty);
        }
        // 0x4005
        pub fn write_pulse2_sweep(self: *Self, value: SweepPayload) void {
            self.pulse2.sweep = .{
                .enabled = value.enabled,
                .mode = if (value.negate) .twos_complement else .increase,
                .shift = value.shift,
                .period = value.period,
                .counter = value.period,
            };
        }
        // 0x4006
        pub fn write_pulse2_timer_lo(self: *Self, value: u8) void {
            self.pulse2.period = self.pulse2.period & 0x700 | value;
        }
        // 0x4007
        pub fn write_pulse2_timer_hi(self: *Self, value: LengthAndTimerHi) void {
            self.pulse2.period = self.pulse2.period & 0x0FF | @as(u11, value.timer_hi) << 8;
            self.pulse2.length_counter = length_counters[value.length_index];
            self.pulse2.envelope.reset();
        }

        // 0x4008
        pub fn write_triangle_ctrl(self: *Self, value: u8) void {
            self.triangle.control_flag = (value & 0x80) != 0;
            self.triangle.linear_counter_reload_value = @truncate(value & 0x7F);
        }
        // 0x400A
        pub fn write_triangle_timer_lo(self: *Self, value: u8) void {
            self.triangle.timer_period = (self.triangle.timer_period & 0x700) | @as(u11, value);
        }
        // 0x400B
        pub fn write_triangle_timer_hi(self: *Self, value: u8) void {
            const timer_high: u11 = @as(u11, value & 0x07) << 8;
            self.triangle.timer_period = (self.triangle.timer_period & 0x0FF) | timer_high;

            if (self.triangle.enabled) {
                const length_index: u5 = @truncate(value >> 3);
                self.triangle.length_counter = length_counters[length_index];
            }

            self.triangle.linear_counter_reload_flag = true;
        }

        // 0x400C
        pub fn write_noise_ctrl(self: *Self, value: NoiseEnveleopPayload) void {
            self.noise.envelope = if (value.envelope.disabled)
                .{ .constant = value.envelope.period_or_volume }
            else
                .{ .decay = .{
                    .counter = value.envelope.period_or_volume,
                    .period = value.envelope.period_or_volume,
                    .repeat = value.envelope.loop,
                } };
        }

        // 0x400E
        pub fn write_noise_period(self: *Self, value: NoiseModeAndPeriodPayload) void {
            self.noise.mode = value.mode;
            self.noise.period = Noise.period_table[value.period];
        }
        // 0x400F
        pub fn write_noise_length(self: *Self, value: NoiseLengthPayload) void {
            if (self.noise.enabled) {
                self.noise.length_counter = length_counters[value.length_index];
            }
            self.noise.envelope.reset();
        }

        pub fn write_dmc_ctrl(_: *Self) void {}
        pub fn write_dmc_load(_: *Self) void {}
        pub fn write_dmc_address(_: *Self) void {}
        pub fn write_dmc_length(_: *Self) void {}

        // 0x4015
        pub fn write_status(self: *Self, value: StatusPayload) void {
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

        pub fn clock_envelops(self: *Self) void {
            self.pulse1.envelope.tick();
            self.pulse2.envelope.tick();
            self.noise.envelope.tick();
        }

        pub fn clock_all_channels(self: *Self) void {
            self.pulse1.tick();
            self.pulse2.tick();
            self.noise.tick();
            self.dmc.tick();
        }

        pub fn clock_length_counter_and_sweep_units(self: *Self) void {
            self.pulse1.clockLengthCounter();
            self.pulse2.clockLengthCounter();
            self.pulse1.clockSweep();
            self.pulse2.clockSweep();
            self.triangle.clockLengthCounter();
            self.noise.clockLengthCounter();
        }

        fn mix(self: *Self) i32 {
            const pulse = self.pulse1.getSample() + self.pulse2.getSample();
            const triangle: u32 = self.triangle.getSample();
            const noise: u32 = self.noise.getSample();
            return pulse_table[pulse] + tnd_table[3 * triangle + 2 * noise];
        }

        fn emitSample(self: *Self) void {
            self.audio_buffer[self.audio_buffer_fill] = self.dc_blocker.filter(self.mix());
            self.audio_buffer_fill += 1;
            if (self.audio_buffer_fill == self.audio_buffer.len) {
                self.audio_buffer = self.frontend.swapAudioBuffer(self.audio_buffer);
                self.audio_buffer_fill = 0;
                std.debug.assert(self.audio_buffer.len > 0);
            }
        }

        pub fn run(self: *Self, cpu_cycles: u32) void {
            self.elapsed_cycles += cpu_cycles;
            for (0..cpu_cycles) |_| self.tick();
        }

        fn tick(self: *Self) void {
            self.triangle.tick();
            if (self.sequence_tick % 2 == 0) {
                self.clock_all_channels();
            }

            self.sample_phase += self.sample_rate;
            if (self.sample_phase >= cpu_clock_hz) {
                self.sample_phase -= cpu_clock_hz;
                self.emitSample();
            }

            // every 7457.5 ticks, progress the sequencer
            self.sequence_tick += 1;
            switch (self.sequence_tick) {
                // step 1
                7457 => {
                    self.clock_envelops();
                    self.triangle.clockLinearCounter();
                    if (self.sequencer_mode == .FiveSteps) {
                        self.clock_length_counter_and_sweep_units();
                    }
                },
                // step 2
                14915 => {
                    self.clock_envelops();
                    self.triangle.clockLinearCounter();
                    if (self.sequencer_mode == .FourSteps) {
                        self.clock_length_counter_and_sweep_units();
                    }
                },
                // step 3
                22372 => {
                    self.clock_envelops();
                    self.triangle.clockLinearCounter();
                    if (self.sequencer_mode == .FiveSteps) {
                        self.clock_length_counter_and_sweep_units();
                    }
                },
                // step 4
                29830 => {
                    self.clock_envelops();
                    self.triangle.clockLinearCounter();
                    if (self.sequencer_mode == .FourSteps) {
                        self.clock_length_counter_and_sweep_units();
                        if (!self.disable_interrupt) {
                            self.cpu.set_irq(1);
                        }
                        self.sequence_tick = 0;
                    }
                },
                // step 5
                37287 => self.sequence_tick = 0,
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
            for (0..frame_count) |_| system.nes.run_one_frame();

            const expected = sample_rate * system.nes.apu.elapsed_cycles / cpu_clock_hz;
            try std.testing.expectEqual(expected, system.producedSampleCount());
        }
    }
}

test "a silent APU produces all-zero samples" {
    const rom = buildRom(0, 1, &.{
        0x4C, 0x00, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    for (0..10) |_| system.nes.run_one_frame();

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
    for (0..60) |_| system.nes.run_one_frame();

    const samples = system.frontend.handed_over_samples;
    const peak_to_peak = @as(i64, samples.max) - samples.min;
    const average = @divTrunc(samples.sum, @as(i64, @intCast(samples.count)));
    try std.testing.expect(peak_to_peak > 4000);
    try std.testing.expect(@abs(average) * 100 < peak_to_peak);
}
