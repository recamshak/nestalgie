//! Length counter shared by the pulse, triangle and noise channels. See https://www.nesdev.org/wiki/APU_Length_Counter

/// Length counter loads indexed by the top five bits of `$4003`, `$4007`, `$400B` and `$400F`.
const loads = [32]u8{
    0x0A, 0xFE,
    0x14, 0x02,
    0x28, 0x04,
    0x50, 0x06,
    0xA0, 0x08,
    0x3C, 0x0A,
    0x0E, 0x0C,
    0x1A, 0x0E,
    0x0C, 0x10,
    0x18, 0x12,
    0x30, 0x14,
    0x60, 0x16,
    0xC0, 0x18,
    0x48, 0x1A,
    0x10, 0x1C,
    0x20, 0x1E,
};

/// Stops its channel once it has counted down to 0.
pub const LengthCounter = struct {
    count: u8 = 0,
    halted: bool = false,
    enabled: bool = false,

    pub fn transferState(self: *LengthCounter, stream: anytype) !void {
        try stream.values(.{ &self.count, &self.halted, &self.enabled });
    }

    /// Ignored while the channel is disabled.
    pub fn load(self: *LengthCounter, index: u5) void {
        if (self.enabled) self.count = loads[index];
    }

    /// Disabling clears the count.
    pub fn setEnabled(self: *LengthCounter, enabled: bool) void {
        self.enabled = enabled;
        if (!enabled) self.count = 0;
    }

    /// Clocked every half frame.
    pub fn clock(self: *LengthCounter) void {
        if (self.count > 0 and !self.halted) self.count -= 1;
    }

    pub fn isActive(self: *const LengthCounter) bool {
        return self.count > 0;
    }
};

const testing = @import("std").testing;

/// Length index 3 loads 2.
const short_length_index = 3;

test "a loaded length counter counts down to 0 and stays there" {
    var counter: LengthCounter = .{};
    counter.setEnabled(true);
    try testing.expect(!counter.isActive());
    counter.load(short_length_index);
    counter.clock();
    try testing.expect(counter.isActive());
    counter.clock();
    try testing.expect(!counter.isActive());
    counter.clock();
    try testing.expect(!counter.isActive());
}

test "a halted length counter keeps its count until it is released" {
    var counter: LengthCounter = .{};
    counter.setEnabled(true);
    counter.load(short_length_index);
    counter.halted = true;
    for (0..3) |_| counter.clock();
    try testing.expect(counter.isActive());

    counter.halted = false;
    counter.clock();
    try testing.expect(counter.isActive());
    counter.clock();
    try testing.expect(!counter.isActive());
}

test "disabling a length counter clears it and ignores loads until it is enabled again" {
    var counter: LengthCounter = .{};
    counter.setEnabled(true);
    counter.load(short_length_index);
    counter.setEnabled(false);
    try testing.expect(!counter.isActive());

    counter.load(short_length_index);
    counter.setEnabled(true);
    try testing.expect(!counter.isActive());

    counter.load(short_length_index);
    try testing.expect(counter.isActive());
}
