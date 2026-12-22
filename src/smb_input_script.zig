//! Controller input that starts Super Mario Bros. and runs through several screens of world 1-1.
//! The last life is lost before frame 3000. The game then returns to the title screen and its demo.
//! It depends on the frame number only, so every run feeds the game the same input.
const std = @import("std");
const Controller = @import("./controller.zig");

/// `frame` counts emulated frames from power-on, starting at 0.
pub fn controller1(frame: u32) Controller.Status {
    const run_and_jump_start = 251;
    const jump_toggle_interval = 25;
    return switch (frame) {
        60...65 => .{ .start = 1 },
        run_and_jump_start...std.math.maxInt(u32) => .{
            .right = 1,
            .b = 1,
            .a = @intFromBool((frame / jump_toggle_interval) % 2 == 0),
        },
        else => .{},
    };
}
