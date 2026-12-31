//! Channel timers advanced in batches of CPU cycles. See https://www.nesdev.org/wiki/APU#Glossary
const std = @import("std");

/// Counts down the CPU cycles between the waveform steps of a channel.
pub const Timer = struct {
    /// CPU cycles until the next step, the cycle of the step included.
    countdown: u32 = 1,

    pub fn transferState(self: *Timer, stream: anytype) !void {
        try stream.fields(self, .{.countdown});
        try stream.require(self.countdown > 0);
    }

    /// How a batch of cycles splits around the steps it contains.
    pub const Span = struct {
        steps: u32,
        /// Cycles at the level before the first step. All cycles of the batch when `steps` is 0.
        cycles_before_first_step: u32,
        /// Cycles at the level after the last step, the cycle of the step included.
        cycles_after_last_step: u32,
    };

    /// Runs `cycles` CPU cycles with a step every `period` cycles.
    pub fn advance(self: *Timer, cycles: u32, period: u32) Span {
        std.debug.assert(period > 0);
        if (cycles < self.countdown) {
            self.countdown -= cycles;
            return .{ .steps = 0, .cycles_before_first_step = cycles, .cycles_after_last_step = 0 };
        }
        const cycles_after_first_step = cycles - self.countdown;
        const cycles_before_first_step = self.countdown - 1;
        const cycles_since_last_step = cycles_after_first_step % period;
        self.countdown = period - cycles_since_last_step;
        return .{
            .steps = 1 + cycles_after_first_step / period,
            .cycles_before_first_step = cycles_before_first_step,
            .cycles_after_last_step = cycles_since_last_step + 1,
        };
    }
};

/// Cyclic waveform of `len` levels with prefix sums, so a batch sums its levels without visiting every step.
pub fn Sequence(comptime len: comptime_int) type {
    return struct {
        const Self = @This();

        levels: [len]u8,
        /// `prefix_sums[i]` is the sum of `levels[0..i]`.
        prefix_sums: [len + 1]u32,

        pub fn init(levels: [len]u8) Self {
            var prefix_sums: [len + 1]u32 = undefined;
            prefix_sums[0] = 0;
            for (levels, 0..) |level, i| prefix_sums[i + 1] = prefix_sums[i] + level;
            return .{ .levels = levels, .prefix_sums = prefix_sums };
        }

        /// Sum of the levels over the cycles of `span`, for a channel at `position` that steps every `period` cycles.
        pub fn spanSum(self: *const Self, position: u32, span: Timer.Span, period: u32) u32 {
            var sum = self.levels[position] * span.cycles_before_first_step;
            if (span.steps > 0) {
                sum += self.rangeSum((position + 1) % len, span.steps - 1) * period;
                sum += self.levels[(position + span.steps) % len] * span.cycles_after_last_step;
            }
            return sum;
        }

        /// Sum of `count` consecutive levels from `position`, wrapping around.
        fn rangeSum(self: *const Self, position: u32, count: u32) u32 {
            const end = position + count % len;
            const partial = if (end <= len)
                self.prefix_sums[end] - self.prefix_sums[position]
            else
                self.prefix_sums[len] - self.prefix_sums[position] + self.prefix_sums[end - len];
            return count / len * self.prefix_sums[len] + partial;
        }
    };
}

const testing = std.testing;

test "a batch sums the same levels as single cycles for any batch size" {
    const sequence = Sequence(4).init(.{ 3, 0, 7, 1 });
    const period = 5;
    for ([_]u32{ 1, 2, 4, 5, 6, 13, 20, 21, 97 }) |batch_cycles| {
        var batched: Timer = .{};
        var single: Timer = .{};
        var batched_position: u32 = 0;
        var single_position: u32 = 0;
        for (0..8) |_| {
            const span = batched.advance(batch_cycles, period);
            const batched_sum = sequence.spanSum(batched_position, span, period);
            batched_position = (batched_position + span.steps) % 4;

            var single_sum: u32 = 0;
            for (0..batch_cycles) |_| {
                single_position = (single_position + single.advance(1, period).steps) % 4;
                single_sum += sequence.levels[single_position];
            }
            try testing.expectEqual(single_sum, batched_sum);
            try testing.expectEqual(single_position, batched_position);
            try testing.expectEqual(single.countdown, batched.countdown);
        }
    }
}
