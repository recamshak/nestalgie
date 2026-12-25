//! Maps a brightness level in percent to the duty of the backlight PWM.
const std = @import("std");

/// Keeps the picture visible at 0%.
const lowest_duty = 0.05;

/// Perceived lightness is roughly the cube root of luminance, so equal level steps look like equal brightness steps.
pub fn pwmDuty(percent: u8, full_duty: u32) u32 {
    std.debug.assert(percent <= 100);
    const lowest_lightness = comptime std.math.cbrt(@as(f32, lowest_duty));
    const dimming = @as(f32, @floatFromInt(100 - percent)) / 100;
    const lightness = 1 - (1 - lowest_lightness) * dimming;
    const luminance = lightness * lightness * lightness;
    return @intFromFloat(@ceil(luminance * @as(f32, @floatFromInt(full_duty))));
}

const test_full_duty = 1024;

test "100% is full duty" {
    try std.testing.expectEqual(test_full_duty, pwmDuty(100, test_full_duty));
}

test "0% is about 5% duty and no level goes below 5%" {
    try std.testing.expectApproxEqAbs(0.05, dutyRatio(0), 0.002);
    for (0..101) |percent| try std.testing.expect(dutyRatio(@intCast(percent)) >= 0.05);
}

test "every level is brighter than the one below" {
    for (1..101) |percent| {
        try std.testing.expect(pwmDuty(@intCast(percent), test_full_duty) > pwmDuty(@intCast(percent - 1), test_full_duty));
    }
}

test "50% is below half duty because the curve is perceptual" {
    try std.testing.expectApproxEqAbs(0.32, dutyRatio(50), 0.01);
}

fn dutyRatio(percent: u8) f64 {
    return @as(f64, @floatFromInt(pwmDuty(percent, test_full_duty))) / test_full_duty;
}
