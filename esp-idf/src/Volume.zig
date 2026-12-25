//! Scales audio samples in software, because the MAX98357A has no volume control over I2S.
const std = @import("std");
const perceptual_curve = @import("perceptual_curve.zig");

const Volume = @This();

const unity_gain = 1 << 15;

/// Fixed point with 15 fractional bits. A 16-bit sample times `unity_gain` fits in an `i32`.
gain: i32,
target_gain: i32,

pub fn init(percent: u8) Volume {
    const gain = gainFromPercent(percent);
    return .{ .gain = gain, .target_gain = gain };
}

pub fn set(self: *Volume, percent: u8) void {
    self.target_gain = gainFromPercent(percent);
}

/// Spreads a gain change over all `samples`, because a sudden change is audible as a click.
pub fn apply(self: *Volume, samples: []i16) void {
    const sample_count: i32 = @intCast(samples.len);
    const gain_change = self.target_gain - self.gain;
    for (samples, 1..) |*sample, position| {
        const gain = self.gain + @divTrunc(gain_change * @as(i32, @intCast(position)), sample_count);
        sample.* = @intCast(@divTrunc(sample.* * gain, unity_gain));
    }
    self.gain = self.target_gain;
}

fn gainFromPercent(percent: u8) i32 {
    std.debug.assert(percent <= 100);
    const amplitude = perceptual_curve.toPhysical(@as(f32, @floatFromInt(percent)) / 100);
    return @intFromFloat(amplitude * unity_gain);
}

const test_samples = [_]i16{ std.math.minInt(i16), -12345, -1, 0, 1, 12345, std.math.maxInt(i16) };

test "0% is silent" {
    try std.testing.expectEqual(@as([test_samples.len]i16, @splat(0)), scaled(0));
}

test "100% leaves the samples unchanged" {
    try std.testing.expectEqual(test_samples, scaled(100));
}

test "no level is quieter than the one below" {
    for (1..101) |percent| {
        const quieter = scaled(@intCast(percent - 1));
        const louder = scaled(@intCast(percent));
        for (quieter, louder) |quieter_sample, louder_sample| {
            try std.testing.expect(@abs(louder_sample) >= @abs(quieter_sample));
        }
    }
}

test "50% is an eighth of the amplitude because the curve is perceptual" {
    try std.testing.expectEqual(-4096, scaled(50)[0]);
}

test "a change ramps over one buffer without a jump and then holds" {
    const buffer_samples = 256;
    const full = std.math.maxInt(i16);
    const rounding = 2;
    for ([_]struct { from: u8, to: u8, first: i16, last: i16 }{
        .{ .from = 0, .to = 100, .first = 0, .last = full },
        .{ .from = 100, .to = 0, .first = full, .last = 0 },
    }) |change| {
        var volume: Volume = .init(change.from);
        volume.set(change.to);
        var samples: [2 * buffer_samples]i16 = @splat(full);
        volume.apply(samples[0..buffer_samples]);
        volume.apply(samples[buffer_samples..]);

        var previous: i32 = change.first;
        for (samples) |sample| {
            try std.testing.expect(@abs(sample - previous) <= full / buffer_samples + rounding);
            previous = sample;
        }
        for (samples[buffer_samples - 1 ..]) |sample| try std.testing.expectEqual(change.last, sample);
    }
}

fn scaled(percent: u8) [test_samples.len]i16 {
    var samples = test_samples;
    var volume: Volume = .init(percent);
    volume.apply(&samples);
    return samples;
}
