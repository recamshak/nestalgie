//! Delta modulation channel. See https://www.nesdev.org/wiki/APU_DMC
const std = @import("std");
const Timer = @import("./timer.zig").Timer;

/// `$4010`.
pub const Control = packed struct(u8) {
    rate_index: u4 = 0,
    _padding: u2 = 0,
    loop: bool = false,
    irq_enabled: bool = false,
};

/// NTSC output step periods in CPU cycles, indexed by the low four bits of `$4010`.
pub const period_table = [_]u12{ 428, 380, 340, 320, 286, 254, 226, 214, 190, 160, 142, 128, 106, 84, 72, 54 };

const Self = @This();

timer: Timer = .{},
/// CPU cycles between two output steps.
period: u12 = period_table[0],
loop: bool = false,
irq_enabled: bool = false,
/// DMC IRQ flag, reported by bit 7 of `$4015`.
interrupt: bool = false,

sample_address: u16 = 0xC000,
sample_length: u16 = 1,
/// Address of the next byte the memory reader fetches.
current_address: u16 = 0xC000,
bytes_remaining: u16 = 0,

sample_buffer: ?u8 = null,
shift_register: u8 = 0,
/// Output steps left in the current output cycle, from 8 down to 1.
bits_remaining: u8 = 8,
silence: bool = true,
/// 7-bit output level.
output: u7 = 0,

pub fn transferState(self: *Self, stream: anytype) !void {
    try stream.values(.{
        &self.timer,
        &self.period,
        &self.loop,
        &self.irq_enabled,
        &self.interrupt,
        &self.sample_address,
        &self.sample_length,
        &self.current_address,
        &self.bytes_remaining,
        &self.sample_buffer,
        &self.shift_register,
        &self.bits_remaining,
        &self.silence,
        &self.output,
    });
    try stream.require(std.mem.findScalar(u12, &period_table, self.period) != null);
    // A fetch from a register would run the APU from within itself.
    try stream.require(self.sample_address >= 0x8000 and self.current_address >= 0x8000);
    try stream.require(self.bits_remaining >= 1 and self.bits_remaining <= 8);
}

pub fn writeControl(self: *Self, value: Control) void {
    self.period = period_table[value.rate_index];
    self.loop = value.loop;
    self.irq_enabled = value.irq_enabled;
    if (!value.irq_enabled) self.interrupt = false;
}

/// `$4011`.
pub fn writeOutputLevel(self: *Self, value: u8) void {
    self.output = @truncate(value);
}

/// `$4012`.
pub fn writeSampleAddress(self: *Self, value: u8) void {
    self.sample_address = 0xC000 + @as(u16, value) * 64;
}

/// `$4013`.
pub fn writeSampleLength(self: *Self, value: u8) void {
    self.sample_length = @as(u16, value) * 16 + 1;
}

/// Bit 4 of a `$4015` write. Starting a stopped sample fetches its first byte at once.
/// `memory` provides `read_u8(address: u16) u8`.
pub fn setEnabled(self: *Self, enabled: bool, memory: anytype) void {
    self.interrupt = false;
    if (!enabled) {
        self.bytes_remaining = 0;
    } else if (self.bytes_remaining == 0) {
        self.restartSample();
        self.fetchIfEmpty(memory);
    }
}

pub fn getSample(self: *const Self) u8 {
    return self.output;
}

/// Whether sample bytes remain to be fetched, reported by bit 4 of `$4015`.
pub fn isActive(self: *const Self) bool {
    return self.bytes_remaining > 0;
}

/// Runs `cycles` CPU cycles and returns the sum of the output level over them.
/// The level changes at most once per period. A channel with nothing left to play only advances its timer.
pub fn advance(self: *Self, cycles: u32, memory: anytype) u32 {
    const period_cycles: u32 = self.period;
    const span = self.timer.advance(cycles, period_cycles);
    const output: u32 = self.output;
    if (self.isIdle()) {
        self.skipOutputSteps(span.steps);
        return output * cycles;
    }
    var sum = output * span.cycles_before_first_step;
    for (0..span.steps) |step| {
        self.clockOutput(memory);
        const cycles_at_level = if (step + 1 == span.steps) span.cycles_after_last_step else period_cycles;
        sum += @as(u32, self.output) * cycles_at_level;
    }
    return sum;
}

/// Moves the position in the output cycle by `steps` without playing them, so that a restarted sample keeps hardware timing.
fn skipOutputSteps(self: *Self, steps: u32) void {
    // `bits_remaining - 1` counts down from 7 to 0 and wraps around to 7.
    const steps_left_in_cycle = self.bits_remaining - 1;
    self.bits_remaining = @intCast((steps_left_in_cycle + 8 - steps % 8) % 8 + 1);
}

/// Silenced with no byte waiting, the output steps change nothing until a sample restarts.
fn isIdle(self: *const Self) bool {
    return self.silence and self.sample_buffer == null;
}

fn clockOutput(self: *Self, memory: anytype) void {
    if (!self.silence) {
        if (self.shift_register & 1 == 1) {
            if (self.output <= 125) self.output += 2;
        } else {
            if (self.output >= 2) self.output -= 2;
        }
    }
    self.shift_register >>= 1;
    self.bits_remaining -= 1;
    if (self.bits_remaining == 0) {
        self.bits_remaining = 8;
        if (self.sample_buffer) |byte| {
            self.silence = false;
            self.shift_register = byte;
            self.sample_buffer = null;
            self.fetchIfEmpty(memory);
        } else {
            self.silence = true;
        }
    }
}

fn restartSample(self: *Self) void {
    self.current_address = self.sample_address;
    self.bytes_remaining = self.sample_length;
}

/// The memory reader refills an empty sample buffer. The CPU stall cycles of the fetch are ignored.
fn fetchIfEmpty(self: *Self, memory: anytype) void {
    if (self.sample_buffer != null or self.bytes_remaining == 0) return;
    self.sample_buffer = memory.read_u8(self.current_address);
    self.current_address = if (self.current_address == 0xFFFF) 0x8000 else self.current_address + 1;
    self.bytes_remaining -= 1;
    if (self.bytes_remaining == 0) {
        if (self.loop) {
            self.restartSample();
        } else if (self.irq_enabled) {
            self.interrupt = true;
        }
    }
}

const testing = std.testing;

/// Sample memory at `$C000` that counts the fetches of each byte.
const TestMemory = struct {
    bytes: [17]u8 = @splat(0),
    fetches: [17]u32 = @splat(0),

    pub fn read_u8(self: *TestMemory, address: u16) u8 {
        const offset = address - 0xC000;
        self.fetches[offset] += 1;
        return self.bytes[offset];
    }
};

/// A DMC that plays the 17 bytes at `$C000` at the fastest rate, 54 cycles per output step.
fn startedDmc(memory: *TestMemory, control: Control, level: u7) Self {
    var dmc: Self = .{};
    dmc.writeControl(control);
    dmc.writeOutputLevel(level);
    dmc.writeSampleAddress(0);
    dmc.writeSampleLength(1);
    dmc.setEnabled(true, memory);
    return dmc;
}

const fastest_rate = 15;
/// Steps of the fastest rate happen at cycles 1, 55, 109, ... The first output cycle has no byte to play,
/// so the first byte plays from step 9 and the last of the 17 bytes is fetched at step 8 × 16.
const first_change_cycle = 1 + 54 * 8;
const last_fetch_cycle = 1 + 54 * (8 * 16 - 1);

/// Even bytes raise the level 8 times and odd bytes lower it 8 times.
fn sawtoothMemory() TestMemory {
    var memory: TestMemory = .{};
    for (&memory.bytes, 0..) |*byte, i| byte.* = if (i % 2 == 0) 0xFF else 0x00;
    return memory;
}

test "a sample plays one output step of 2 per bit at its rate and finishes after its last byte" {
    var memory = sawtoothMemory();
    var dmc = startedDmc(&memory, .{ .rate_index = fastest_rate }, 64);

    var changes: u32 = 0;
    var expected_level: u7 = 64;
    var cycle: u32 = 0;
    while (cycle < first_change_cycle + 54 * 200) {
        cycle += 1;
        _ = dmc.advance(1, &memory);
        try testing.expectEqual(cycle < last_fetch_cycle, dmc.isActive());
        if (dmc.output == expected_level) continue;

        try testing.expect(changes < 17 * 8);
        try testing.expectEqual(first_change_cycle + 54 * changes, cycle);
        if (changes / 8 % 2 == 0) expected_level += 2 else expected_level -= 2;
        try testing.expectEqual(expected_level, dmc.output);
        changes += 1;
    }
    try testing.expectEqual(17 * 8, changes);
    try testing.expectEqual(80, dmc.output);
    try testing.expectEqualSlices(u32, &@as([17]u32, @splat(1)), &memory.fetches);
    try testing.expect(!dmc.interrupt);
}

test "a non-looping sample with IRQ enabled raises the DMC IRQ when it fetches its last byte" {
    var memory = sawtoothMemory();
    var dmc = startedDmc(&memory, .{ .rate_index = fastest_rate, .irq_enabled = true }, 64);
    _ = dmc.advance(last_fetch_cycle - 1, &memory);
    try testing.expect(!dmc.interrupt);
    _ = dmc.advance(1, &memory);
    try testing.expect(dmc.interrupt);

    dmc.writeControl(.{ .rate_index = fastest_rate });
    try testing.expect(!dmc.interrupt);
}

test "a looping sample restarts from its start address without raising the IRQ" {
    var memory = sawtoothMemory();
    var dmc = startedDmc(&memory, .{ .rate_index = fastest_rate, .loop = true, .irq_enabled = true }, 64);
    // The second pass fetches its first byte with the last byte of the first pass.
    _ = dmc.advance(last_fetch_cycle - 1, &memory);
    try testing.expectEqual(0, memory.fetches[16]);
    _ = dmc.advance(1, &memory);
    try testing.expectEqual(1, memory.fetches[16]);
    try testing.expectEqual(1, memory.fetches[0]);
    _ = dmc.advance(54 * 8, &memory);
    try testing.expectEqual(2, memory.fetches[0]);
    try testing.expect(dmc.isActive());
    try testing.expect(!dmc.interrupt);
}

test "a DMC batch sums the same output as single cycles, through a sample, a stop and a restart" {
    var batched_memory = sawtoothMemory();
    var single_memory = sawtoothMemory();
    var batched = startedDmc(&batched_memory, .{ .rate_index = 13 }, 30);
    var single = startedDmc(&single_memory, .{ .rate_index = 13 }, 30);
    for (0..2) |_| {
        for (0..600) |_| {
            const batch_cycles = 37;
            var single_sum: u32 = 0;
            for (0..batch_cycles) |_| single_sum += single.advance(1, &single_memory);
            try testing.expectEqual(single_sum, batched.advance(batch_cycles, &batched_memory));
            try testing.expectEqual(single.output, batched.output);
        }
        try testing.expect(!batched.isActive());
        batched.setEnabled(true, &batched_memory);
        single.setEnabled(true, &single_memory);
    }
    try testing.expectEqual(single.bits_remaining, batched.bits_remaining);
}

test "an idle DMC holds the level last written to $4011" {
    var memory: TestMemory = .{};
    var dmc: Self = .{};
    dmc.writeOutputLevel(0xFF);
    try testing.expectEqual(127 * 1000, dmc.advance(1000, &memory));
    try testing.expectEqual(0, memory.fetches[0]);
}
