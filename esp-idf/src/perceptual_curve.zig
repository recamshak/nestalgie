//! Perceived lightness is roughly the cube root of luminance. The same cube on the sound amplitude is a common volume taper.
//! Arguments and results are ratios of full scale.
const std = @import("std");

pub fn toPhysical(perceived: f32) f32 {
    return perceived * perceived * perceived;
}

pub fn toPerceived(physical: f32) f32 {
    return std.math.cbrt(physical);
}
