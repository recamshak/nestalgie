//! Scales audio samples in software, because the MAX98357A has no volume control over I2S.
const std = @import("std");
const perceptual_curve = @import("perceptual_curve.zig");

const Volume = @This();

const unity_gain = 1 << 15;

/// Fixed point with 15 fractional bits. A 16-bit sample times `unity_gain` fits in an `i32`.
gain: i32,

pub fn init(percent: u8) Volume {
    std.debug.assert(percent <= 100);
    const amplitude = perceptual_curve.toPhysical(@as(f32, @floatFromInt(percent)) / 100);
    return .{ .gain = @intFromFloat(amplitude * unity_gain) };
}

pub fn apply(self: Volume, samples: []i16) void {
    for (samples) |*sample| sample.* = @intCast(@divTrunc(sample.* * self.gain, unity_gain));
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

fn scaled(percent: u8) [test_samples.len]i16 {
    var samples = test_samples;
    Volume.init(percent).apply(&samples);
    return samples;
}
