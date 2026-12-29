const Self = @This();
pub const Status = packed struct(u8) {
    a: u1 = 0,
    b: u1 = 0,
    select: u1 = 0,
    start: u1 = 0,
    up: u1 = 0,
    down: u1 = 0,
    left: u1 = 0,
    right: u1 = 0,

    /// The buttons that are down now and were up in `previous`.
    pub fn pressedSince(self: Status, previous: Status) Status {
        return @bitCast(@as(u8, @bitCast(self)) & ~@as(u8, @bitCast(previous)));
    }
};

/// The buttons that act in the menu when they are released without the other one.
pub const ShortcutButton = enum { select, start };

/// The controller ports do not drive bits 5 to 7, which keep the high byte of the port address from the operand fetch.
/// Paperboy only accepts a button when the read returns exactly $41.
const open_bus_bits = 0x40;

/// The buttons of the current frame.
controller1: Status = .{},
shift_register: u8 = 0,

/// Leaves out `controller1`, which every frame sets.
pub fn transferState(self: *Self, stream: anytype) !void {
    try stream.values(.{&self.shift_register});
}

// $4016 write
pub fn latch(self: *Self) void {
    self.shift_register = @bitCast(self.controller1);
}

// $4016 read
pub fn readController1(self: *Self) u8 {
    defer self.shift_register >>= 1;
    return open_bus_bits | (self.shift_register & 1);
}

// $4017 read
pub fn readController2(_: *Self) u8 {
    return open_bus_bits;
}
