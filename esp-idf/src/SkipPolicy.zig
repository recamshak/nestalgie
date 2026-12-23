//! Decides which frames are drawn from the fill level of the audio queue, which drops when emulation is late.
const std = @import("std");

const SkipPolicy = @This();

/// Bounds how long the picture stands still when even skipped frames are too slow for the audio.
const max_consecutive_skips = 3;

pub const AudioQueue = struct {
    /// Includes the buffer being sent.
    queued_buffers: u32,
    capacity: u32,
};

consecutive_skips: u32 = 0,

pub fn drawNextFrame(self: *SkipPolicy, audio_queue: AudioQueue) bool {
    const emulation_is_late = audio_queue.queued_buffers * 2 < audio_queue.capacity;
    if (emulation_is_late and self.consecutive_skips < max_consecutive_skips) {
        self.consecutive_skips += 1;
        return false;
    }
    self.consecutive_skips = 0;
    return true;
}

const full_queue: AudioQueue = .{ .queued_buffers = 6, .capacity = 6 };
const half_full_queue: AudioQueue = .{ .queued_buffers = 3, .capacity = 6 };
const low_queue: AudioQueue = .{ .queued_buffers = 2, .capacity = 6 };

test "every frame is drawn while the queue is at least half full" {
    var policy: SkipPolicy = .{};
    for (0..10) |_| {
        try std.testing.expect(policy.drawNextFrame(full_queue));
        try std.testing.expect(policy.drawNextFrame(half_full_queue));
    }
}

test "a low queue skips frames until it recovers" {
    var policy: SkipPolicy = .{};
    try std.testing.expect(!policy.drawNextFrame(low_queue));
    try std.testing.expect(policy.drawNextFrame(half_full_queue));
}

test "a queue that stays low still draws one frame after three skips" {
    var policy: SkipPolicy = .{};
    for (0..3) |_| {
        for (0..3) |_| try std.testing.expect(!policy.drawNextFrame(low_queue));
        try std.testing.expect(policy.drawNextFrame(low_queue));
    }
}

test "a drawn frame restarts the count of consecutive skips" {
    var policy: SkipPolicy = .{};
    for (0..2) |_| try std.testing.expect(!policy.drawNextFrame(low_queue));
    try std.testing.expect(policy.drawNextFrame(full_queue));
    for (0..3) |_| try std.testing.expect(!policy.drawNextFrame(low_queue));
}
