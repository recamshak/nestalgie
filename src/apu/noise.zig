const Envelope = @import("./envelope.zig").Envelope;
const Timer = @import("./timer.zig").Timer;

mode: u1 = 0,
shift_register: u15 = 1,
envelope: Envelope = .{},
period: u12 = 0,
timer: Timer = .{},
length_counter: u8 = 0,
length_counter_halt: bool = false,
enabled: bool = false,

pub const period_table = [_]u12{ 4, 8, 16, 32, 64, 96, 128, 160, 202, 254, 380, 508, 762, 1016, 2034, 4068 };

const Self = @This();

/// Runs `cycles` CPU cycles and returns the sum of the output level over them.
pub fn advance(self: *Self, cycles: u32) u32 {
    // The timer clocks every second CPU cycle and shifts every `period + 1` clocks.
    const period_cycles = 2 * (@as(u32, self.period) + 1);
    const span = self.timer.advance(cycles, period_cycles);
    var level_sum = self.getSample() * span.cycles_before_first_step;
    for (0..span.steps) |step| {
        self.shift();
        const cycles_at_level = if (step + 1 == span.steps) span.cycles_after_last_step else period_cycles;
        level_sum += self.getSample() * cycles_at_level;
    }
    return level_sum;
}

fn shift(self: *Self) void {
    const feedback = switch (self.mode) {
        0 => (self.shift_register & 0x01) ^ ((self.shift_register & 0x02) >> 1),
        1 => (self.shift_register & 0x01) ^ ((self.shift_register & 0x40) >> 6),
    };
    self.shift_register = (self.shift_register >> 1) | (feedback << 14);
}

pub fn clockLengthCounter(self: *Self) void {
    if (self.length_counter > 0 and !self.length_counter_halt) {
        self.length_counter -= 1;
    }
}

pub fn getSample(self: *const Self) u8 {
    if (self.length_counter == 0 or (self.shift_register & 1) == 0) return 0;
    return self.envelope.volume();
}
