//! Mixes, resamples and filters the levels of the sound channels, and writes the samples to the audio output.
const std = @import("std");
const AudioOutput = @import("./audio_output.zig").AudioOutput;

/// Output level of each channel, or its sum over a number of CPU cycles.
pub const ChannelLevels = struct {
    pulse1: u32 = 0,
    pulse2: u32 = 0,
    triangle: u32 = 0,
    noise: u32 = 0,
    dmc: u32 = 0,
    /// Sum of the sound channels of the cartridge, up to `max_cartridge_level`. See `cartridge_level_weight`.
    cartridge: u32 = 0,

    /// Index into `pulse_table`.
    fn pulseIndex(self: ChannelLevels) u32 {
        return self.pulse1 + self.pulse2;
    }

    /// Index into `tnd_table`.
    fn tndIndex(self: ChannelLevels) u32 {
        return 3 * self.triangle + 2 * self.noise + self.dmc;
    }
};

const cpu_clock_hz: u32 = 1_789_773;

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

const pulse_table = mixerTable(31, 95.52, 8128.0);
const tnd_table = mixerTable(203, 163.67, 24329.0);

/// The levels of the cartridge are mixed linearly. At level 15, they are as loud as a console pulse at volume 15.
const cartridge_level_weight = pulse_table[15] / 15;
/// Two VRC6 pulses at 15 and the sawtooth at 31.
const max_cartridge_level = 15 + 15 + 31;

const mixer_index_fraction_bits = 8;
/// Longest sample window for which `interpolate` stays within `u32`.
const max_window_cycles = std.math.maxInt(u32) / (tnd_table.len << mixer_index_fraction_bits);

/// Looks up the mixer table at the average index over a sample window, interpolating between entries.
fn interpolate(table: []const i32, index_sum: u32, window_cycles: u32) i32 {
    const index = (index_sum << mixer_index_fraction_bits) / window_cycles;
    const whole = index >> mixer_index_fraction_bits;
    const fraction: i32 = @intCast(index & ((1 << mixer_index_fraction_bits) - 1));
    if (fraction == 0) return table[whole];
    return table[whole] + ((table[whole + 1] - table[whole]) * fraction >> mixer_index_fraction_bits);
}

comptime {
    std.debug.assert(max_cartridge_level * cartridge_level_weight * max_window_cycles <= std.math.maxInt(u32));
}

fn mix(pulse_index_sum: u32, tnd_index_sum: u32, cartridge_level_sum: u32, window_cycles: u32) i32 {
    const console = interpolate(&pulse_table, pulse_index_sum, window_cycles) + interpolate(&tnd_table, tnd_index_sum, window_cycles);
    // Saves the division for the games without sound channels in the cartridge.
    if (cartridge_level_sum == 0) return console;
    return console + @as(i32, @intCast(cartridge_level_sum * cartridge_level_weight / window_cycles));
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

pub fn SampleWindow(comptime Frontend: type) type {
    return struct {
        const Self = @This();

        audio: *AudioOutput(Frontend),
        /// Copy of `audio.sample_rate`, which saves a load through the pointer for every sample.
        sample_rate: u32,
        /// CPU cycle at which the current window ends and its sample is written.
        end_cycle: u64,
        window_cycles: u32,
        /// `sample_rate × elapsed cycles - cpu_clock_hz × written samples` at the start of the window.
        phase: u32 = 0,
        /// Sums over the current window of the `pulse_table` index, the `tnd_table` index and the level of the cartridge.
        pulse_index_sum: u32 = 0,
        tnd_index_sum: u32 = 0,
        cartridge_level_sum: u32 = 0,
        dc_blocker: DcBlocker,

        /// Starts the first window at CPU cycle `cycle`. The filter starts from `levels`, so that channels that keep them
        /// give samples of exactly 0.
        pub fn init(audio: *AudioOutput(Frontend), cycle: u64, levels: ChannelLevels) Self {
            std.debug.assert(audio.sample_rate < cpu_clock_hz);
            const first_window_cycles = std.math.divCeil(u32, cpu_clock_hz, audio.sample_rate) catch unreachable;
            std.debug.assert(first_window_cycles <= max_window_cycles);
            return .{
                .audio = audio,
                .sample_rate = audio.sample_rate,
                .end_cycle = cycle + first_window_cycles,
                .window_cycles = first_window_cycles,
                .dc_blocker = .{ .previous_input = mix(levels.pulseIndex(), levels.tndIndex(), levels.cartridge, 1) },
            };
        }

        /// Adds the sums of the levels over the CPU cycles since the last call. `cycle` is the end of these cycles
        /// and is at most `end_cycle`, where the sample is written.
        pub fn add(self: *Self, cycle: u64, level_sums: ChannelLevels) void {
            std.debug.assert(cycle <= self.end_cycle);
            self.pulse_index_sum += level_sums.pulseIndex();
            self.tnd_index_sum += level_sums.tndIndex();
            // Saves a load and a store for the games without sound channels in the cartridge.
            if (level_sums.cartridge != 0) self.cartridge_level_sum += level_sums.cartridge;
            if (cycle == self.end_cycle) self.writeSample();
        }

        fn writeSample(self: *Self) void {
            const sample = mix(self.pulse_index_sum, self.tnd_index_sum, self.cartridge_level_sum, self.window_cycles);
            self.pulse_index_sum = 0;
            self.tnd_index_sum = 0;
            self.cartridge_level_sum = 0;
            self.audio.write(self.dc_blocker.filter(sample));

            // A sample is due at the first cycle where `sample_rate × cycles` reaches `cpu_clock_hz × samples`.
            self.phase = self.phase + self.window_cycles * self.sample_rate - cpu_clock_hz;
            self.window_cycles = std.math.divCeil(u32, cpu_clock_hz - self.phase, self.sample_rate) catch unreachable;
            self.end_cycle += self.window_cycles;
        }
    };
}

const testing = std.testing;

const TestFrontend = struct {
    storage: [2048]i16 = undefined,
    handed_over_count: usize = 0,

    pub fn swapAudioBuffer(self: *TestFrontend, filled: []i16) []i16 {
        self.handed_over_count += filled.len;
        return filled;
    }
};

/// Channels that hold their levels while CPU cycles pass.
const TestChannels = struct {
    window: SampleWindow(TestFrontend),
    cycle: u64,
    levels: ChannelLevels,

    fn start(audio: *AudioOutput(TestFrontend), cycle: u64, levels: ChannelLevels) TestChannels {
        return .{ .window = .init(audio, cycle, levels), .cycle = cycle, .levels = levels };
    }

    fn run(self: *TestChannels, cycles: u64) void {
        const end = self.cycle + cycles;
        while (self.cycle < end) {
            const batch_end = @min(end, self.window.end_cycle);
            const batch_cycles: u32 = @intCast(batch_end - self.cycle);
            var level_sums = self.levels;
            inline for (@typeInfo(ChannelLevels).@"struct".field_names) |channel| @field(level_sums, channel) *= batch_cycles;
            self.window.add(batch_end, level_sums);
            self.cycle = batch_end;
        }
    }
};

test "the sample count follows the sample rate exactly for any buffer length and start cycle" {
    const cycles_per_batch = 113;
    const batch_count = 1000;
    // floor(113,000 cycles × sample rate / 1,789,773 Hz)
    const expected_counts = [_]struct { sample_rate: u32, samples: usize }{
        .{ .sample_rate = 22_050, .samples = 1392 },
        .{ .sample_rate = 32_000, .samples = 2020 },
        .{ .sample_rate = 44_100, .samples = 2784 },
        .{ .sample_rate = 48_000, .samples = 3030 },
    };
    for (expected_counts) |expected| {
        for ([_]usize{ 1, 7, 256, 735, 1000, 2048 }) |buffer_len| {
            for ([_]u64{ 0, 1_000_003 }) |start_cycle| {
                var frontend: TestFrontend = .{};
                var audio: AudioOutput(TestFrontend) = .init(&frontend, expected.sample_rate, frontend.storage[0..buffer_len]);
                var channels: TestChannels = .start(&audio, start_cycle, .{});
                for (0..batch_count) |_| channels.run(cycles_per_batch);
                try testing.expectEqual(expected.samples, frontend.handed_over_count + audio.pendingSamples().len);
            }
        }
    }
}

/// Length of the first window at 44.1 kHz.
const window_cycles_at_44100_hz = 41;

/// The first sample of channels that change from silence to `levels` after `silent_cycles`.
fn sampleWithLevelsAfter(silent_cycles: u32, levels: ChannelLevels) !i16 {
    var frontend: TestFrontend = .{};
    var audio: AudioOutput(TestFrontend) = .init(&frontend, 44_100, &frontend.storage);
    var channels: TestChannels = .start(&audio, 0, .{});
    channels.run(silent_cycles);
    channels.levels = levels;
    channels.run(window_cycles_at_44100_hz - silent_cycles);
    try testing.expectEqual(1, audio.pendingSamples().len);
    return audio.pendingSamples()[0];
}

test "each channel has its own weight in the mix" {
    // 32767 × 95.52 / (8128 / (pulse1 + pulse2) + 100)
    try testing.expectEqual(4876, try sampleWithLevelsAfter(0, .{ .pulse1 = 15 }));
    try testing.expectEqual(8438, try sampleWithLevelsAfter(0, .{ .pulse1 = 15, .pulse2 = 15 }));
    // 32767 × 163.67 / (24329 / (3 × triangle + 2 × noise + dmc) + 100)
    try testing.expectEqual(5887, try sampleWithLevelsAfter(0, .{ .triangle = 10 }));
    try testing.expectEqual(5887, try sampleWithLevelsAfter(0, .{ .noise = 15 }));
    try testing.expectEqual(5887, try sampleWithLevelsAfter(0, .{ .dmc = 30 }));
}

test "the level of the cartridge is mixed linearly, and as loud as a console pulse at level 15" {
    try testing.expectEqual(4875, try sampleWithLevelsAfter(0, .{ .cartridge = 15 }));
    try testing.expectEqual(2 * 4875, try sampleWithLevelsAfter(0, .{ .cartridge = 30 }));
    const console: ChannelLevels = .{ .pulse1 = 15, .triangle = 10 };
    var with_cartridge = console;
    with_cartridge.cartridge = 15;
    try testing.expectEqual(try sampleWithLevelsAfter(0, console) + 4875, try sampleWithLevelsAfter(0, with_cartridge));
    // The average level is 30 × 20 / 41.
    try testing.expectEqual(30 * 20 * 325 / 41, try sampleWithLevelsAfter(21, .{ .cartridge = 30 }));
}

test "the loudest possible mix is clipped and does not wrap around" {
    const loudest: ChannelLevels = .{ .pulse1 = 15, .pulse2 = 15, .triangle = 15, .noise = 15, .dmc = 127, .cartridge = max_cartridge_level };
    var frontend: TestFrontend = .{};
    var audio: AudioOutput(TestFrontend) = .init(&frontend, 44_100, &frontend.storage);
    var channels: TestChannels = .start(&audio, 0, .{});
    for (0..20) |square_wave_half| {
        const is_high = square_wave_half % 2 == 0;
        channels.levels = if (is_high) loudest else .{};
        channels.run(channels.window.end_cycle - channels.cycle);
        const samples = audio.pendingSamples();
        const sample = samples[samples.len - 1];
        if (is_high) try testing.expectEqual(std.math.maxInt(i16), sample) else try testing.expect(sample <= 0);
    }
}

test "a level that changes in the middle of a window counts for the cycles that it lasts" {
    for (0..window_cycles_at_44100_hz + 1) |silent_cycles| {
        const cycles_at_level: u32 = @intCast(window_cycles_at_44100_hz - silent_cycles);
        const average_dmc_level = 82 * cycles_at_level / window_cycles_at_44100_hz;
        try testing.expectEqual(
            try sampleWithLevelsAfter(0, .{ .dmc = average_dmc_level }),
            try sampleWithLevelsAfter(@intCast(silent_cycles), .{ .dmc = 82 }),
        );
    }
    // The average level 81 × 20 / 41 lies between two entries of the mixer table.
    try testing.expect(@abs(try sampleWithLevelsAfter(21, .{ .dmc = 81 }) - 7493) <= 2);
}

test "channels that keep the levels they start with give samples of exactly 0" {
    var frontend: TestFrontend = .{};
    var audio: AudioOutput(TestFrontend) = .init(&frontend, 44_100, &frontend.storage);
    var channels: TestChannels = .start(&audio, 0, .{ .pulse1 = 15, .pulse2 = 4, .triangle = 15, .noise = 7, .dmc = 100, .cartridge = 40 });
    channels.run(10_000);
    try testing.expect(audio.pendingSamples().len > 0);
    try testing.expect(std.mem.allEqual(i16, audio.pendingSamples(), 0));
}
