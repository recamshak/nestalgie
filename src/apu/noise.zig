const std = @import("std");
const Envelope = @import("./envelope.zig").Envelope;
const Timer = @import("./timer.zig").Timer;
const LengthCounter = @import("./length_counter.zig").LengthCounter;

/// `$400C`.
pub const Control = packed struct(u8) {
    envelope: Envelope.Control = .{},
    _padding: u2 = 0,
};

/// `$400E`.
pub const ModeAndPeriod = packed struct(u8) {
    period_index: u4 = 0,
    _padding: u3 = 0,
    mode: u1 = 0,
};

/// `$400F`.
pub const Length = packed struct(u8) {
    _padding: u3 = 0,
    length_index: u5,
};

mode: u1 = 0,
shift_register: u15 = 1,
envelope: Envelope = .{},
/// CPU cycles between two shifts of the shift register.
period: u12 = period_table[0],
timer: Timer = .{},
length_counter: LengthCounter = .{},

/// NTSC shift periods in CPU cycles, indexed by the low four bits of `$400E`.
pub const period_table = [_]u12{ 4, 8, 16, 32, 64, 96, 128, 160, 202, 254, 380, 508, 762, 1016, 2034, 4068 };

const Self = @This();

pub fn transferState(self: *Self, stream: anytype) !void {
    try stream.values(.{ &self.mode, &self.shift_register, &self.envelope, &self.period, &self.timer, &self.length_counter });
    try stream.require(std.mem.findScalar(u12, &period_table, self.period) != null);
}

pub fn writeControl(self: *Self, value: Control) void {
    self.envelope.control = value.envelope;
    self.length_counter.halted = value.envelope.loop;
}

pub fn writeModeAndPeriod(self: *Self, value: ModeAndPeriod) void {
    self.mode = value.mode;
    self.period = period_table[value.period_index];
}

pub fn writeLength(self: *Self, value: Length) void {
    self.length_counter.load(value.length_index);
    self.envelope.restart();
}

pub fn setEnabled(self: *Self, enabled: bool) void {
    self.length_counter.setEnabled(enabled);
}

/// Runs `cycles` CPU cycles and returns the sum of the output level over them.
/// A muted channel only advances its timer and leaves the shift register alone, which costs almost nothing.
pub fn advance(self: *Self, cycles: u32) u32 {
    const period_cycles: u32 = self.period;
    const span = self.timer.advance(cycles, period_cycles);
    if (self.isMuted()) return 0;
    const volume: u32 = self.envelope.volume();
    var high_cycles = self.outputBit() * span.cycles_before_first_step;
    for (0..span.steps) |step| {
        self.shift();
        const cycles_at_level = if (step + 1 == span.steps) span.cycles_after_last_step else period_cycles;
        high_cycles += self.outputBit() * cycles_at_level;
    }
    return volume * high_cycles;
}

fn shift(self: *Self) void {
    const feedback = switch (self.mode) {
        0 => (self.shift_register & 0x01) ^ ((self.shift_register & 0x02) >> 1),
        1 => (self.shift_register & 0x01) ^ ((self.shift_register & 0x40) >> 6),
    };
    self.shift_register = (self.shift_register >> 1) | (feedback << 14);
}

fn isMuted(self: *const Self) bool {
    return !self.length_counter.isActive() or self.envelope.volume() == 0;
}

/// 1 while the shift register lets the envelope volume through.
fn outputBit(self: *const Self) u32 {
    return ~self.shift_register & 1;
}

pub fn getSample(self: *const Self) u8 {
    if (self.isMuted()) return 0;
    return @as(u8, self.envelope.volume()) * @as(u8, @intCast(self.outputBit()));
}

const testing = std.testing;

fn startedNoise(period_index: u4, volume: u4) Self {
    var noise: Self = .{};
    noise.setEnabled(true);
    noise.writeControl(.{ .envelope = .{ .volume_or_period = volume, .constant_volume = true } });
    noise.writeModeAndPeriod(.{ .period_index = period_index });
    noise.writeLength(.{ .length_index = 1 });
    return noise;
}

/// Counts the shift register changes over `cycles` CPU cycles run one at a time. Every shift changes a non-zero register.
fn countShifts(noise: *Self, cycles: u32) u32 {
    var shifts: u32 = 0;
    for (0..cycles) |_| {
        const before = noise.shift_register;
        _ = noise.advance(1);
        if (noise.shift_register != before) shifts += 1;
    }
    return shifts;
}

test "a noise channel shifts once per period table entry in CPU cycles" {
    for ([_]u4{ 0, 3, 8, 15 }) |period_index| {
        var noise = startedNoise(period_index, 15);
        const period = period_table[period_index];
        // The timer starts one cycle from a shift.
        try testing.expectEqual(10, countShifts(&noise, 1 + 9 * @as(u32, period)));
        try testing.expectEqual(0, countShifts(&noise, period - 1));
        try testing.expectEqual(1, countShifts(&noise, 1));
    }
}

test "a muted noise channel does not run its shift register" {
    var silent = startedNoise(0, 0);
    try testing.expectEqual(0, countShifts(&silent, 1000));
    try testing.expectEqual(0, silent.advance(1000));

    var stopped = startedNoise(0, 15);
    stopped.setEnabled(false);
    try testing.expectEqual(0, countShifts(&stopped, 1000));
    try testing.expectEqual(0, stopped.advance(1000));
}

test "a noise batch sums the same output as single cycles" {
    var batched = startedNoise(2, 9);
    var single = startedNoise(2, 9);
    for (0..20) |_| {
        const batch_cycles = 37;
        var single_sum: u32 = 0;
        for (0..batch_cycles) |_| {
            _ = single.advance(1);
            single_sum += single.getSample();
        }
        try testing.expectEqual(single_sum, batched.advance(batch_cycles));
        try testing.expectEqual(single.shift_register, batched.shift_register);
    }
}

test "the loop flag of $400C halts the length counter" {
    var noise = startedNoise(0, 15);
    noise.writeControl(.{ .envelope = .{ .volume_or_period = 15, .constant_volume = true, .loop = true } });
    noise.length_counter.clock();
    try testing.expectEqual(254, noise.length_counter.count);
}
