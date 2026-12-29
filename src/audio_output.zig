//! Owns the audio buffer being filled and its fill position. The menu and the APU both write their samples through it.
const std = @import("std");

/// Must stay at a fixed address while a `Nes` writes to it.
pub fn AudioOutput(comptime Frontend: type) type {
    return struct {
        const Self = @This();

        frontend: *Frontend,
        sample_rate: u32,
        buffer: []i16,
        /// Samples already in `buffer`. Always less than `buffer.len`.
        fill: usize = 0,

        /// `buffer` is the first buffer to fill. `Frontend.swapAudioBuffer` provides the following ones.
        pub fn init(frontend: *Frontend, sample_rate: u32, buffer: []i16) Self {
            std.debug.assert(sample_rate > 0);
            std.debug.assert(buffer.len > 0);
            return .{ .frontend = frontend, .sample_rate = sample_rate, .buffer = buffer };
        }

        /// Hands the buffer over to the frontend as soon as `sample` fills it.
        pub inline fn write(self: *Self, sample: i16) void {
            // `sample` could alias the fields, so locals save reading them again after storing it.
            const buffer = self.buffer;
            const fill = self.fill + 1;
            buffer[fill - 1] = sample;
            if (fill < buffer.len) {
                self.fill = fill;
                return;
            }
            self.buffer = self.frontend.swapAudioBuffer(buffer);
            self.fill = 0;
            std.debug.assert(self.buffer.len > 0);
        }

        /// The samples written since the last buffer was handed over.
        pub fn pendingSamples(self: *const Self) []const i16 {
            return self.buffer[0..self.fill];
        }
    };
}

test "each full buffer is handed over in order when the frontend returns buffers of different lengths" {
    const Frontend = struct {
        storage: [6]i16 = undefined,
        next_lengths: []const usize = &.{ 1, 3, 2 },
        handed_over: [6]i16 = undefined,
        handed_over_count: usize = 0,

        pub fn swapAudioBuffer(self: *@This(), filled: []i16) []i16 {
            @memcpy(self.handed_over[self.handed_over_count..][0..filled.len], filled);
            self.handed_over_count += filled.len;
            const next_length = self.next_lengths[0];
            self.next_lengths = self.next_lengths[1..];
            return self.storage[0..next_length];
        }
    };
    var frontend: Frontend = .{};
    var audio: AudioOutput(Frontend) = .init(&frontend, 44_100, frontend.storage[0..2]);

    // The buffers hold 2, 1, 3 and 2 samples.
    const handed_over_after_write = [_]usize{ 0, 2, 3, 3, 3, 6, 6 };
    for (handed_over_after_write, 1..) |expected, sample| {
        audio.write(@intCast(sample));
        try std.testing.expectEqual(expected, frontend.handed_over_count);
    }
    try std.testing.expectEqualSlices(i16, &.{ 1, 2, 3, 4, 5, 6 }, &frontend.handed_over);
    try std.testing.expectEqualSlices(i16, &.{7}, audio.pendingSamples());
}
