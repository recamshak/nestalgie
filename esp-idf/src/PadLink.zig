//! Hands the state of the pad from the Bluetooth tasks to the emulator. No update depends on
//! the previous value except `disconnections`, which has a single writer, so loads and stores suffice.
const std = @import("std");
const nestalgie = @import("nestalgie");
const PadModel = @import("pad_model.zig").PadModel;

const PadLink = @This();

const Buttons = nestalgie.Controller.Status;

model: std.atomic.Value(PadModel) = .init(.@"8bitdo_ultimate_3c_plus"),
buttons: std.atomic.Value(u8) = .init(0),
connected: std.atomic.Value(bool) = .init(false),
disconnections: std.atomic.Value(u32) = .init(0),
/// Only `poll` accesses it.
polled_disconnections: u32 = 0,

/// The pad may send its first report only once a button is pressed, so it starts with all buttons released.
pub fn connect(self: *PadLink, model: PadModel) void {
    self.model.store(model, .monotonic);
    self.buttons.store(0, .monotonic);
    self.connected.store(true, .release);
}

pub fn disconnect(self: *PadLink) void {
    self.connected.store(false, .monotonic);
    self.disconnections.store(self.disconnections.load(.monotonic) +% 1, .release);
}

/// Keeps the previous buttons if the report cannot be decoded.
pub fn receive(self: *PadLink, report: []const u8) void {
    const buttons = self.model.load(.monotonic).decode(report) orelse return;
    self.buttons.store(@bitCast(buttons), .monotonic);
}

/// Returns null while no pad is connected, and once after a disconnection that ended before this call.
pub fn poll(self: *PadLink) ?Buttons {
    const disconnections = self.disconnections.load(.acquire);
    defer self.polled_disconnections = disconnections;
    if (disconnections != self.polled_disconnections or !self.connected.load(.acquire)) return null;
    return @bitCast(self.buttons.load(.monotonic));
}

const a_pressed = [_]u8{ 0x0f, 0x80, 0x80, 0x80, 0x80, 0, 0, 0x01, 0 };

test "the buttons of the last valid report stay pressed" {
    var link: PadLink = .{};
    try std.testing.expectEqual(null, link.poll());
    link.connect(.@"8bitdo_ultimate_3c_plus");
    try std.testing.expectEqual(Buttons{}, link.poll());
    link.receive(&a_pressed);
    link.receive(a_pressed[0..3]);
    for (0..2) |_| try std.testing.expectEqual(Buttons{ .a = 1 }, link.poll());
}

test "a reconnected pad starts with all buttons released" {
    var link: PadLink = .{};
    link.connect(.@"8bitdo_ultimate_3c_plus");
    link.receive(&a_pressed);
    link.disconnect();
    link.receive(&a_pressed);
    for (0..2) |_| try std.testing.expectEqual(null, link.poll());
    link.connect(.@"8bitdo_ultimate_3c_plus");
    try std.testing.expectEqual(Buttons{}, link.poll());
}

test "a disconnection between two polls is reported once" {
    var link: PadLink = .{};
    link.connect(.@"8bitdo_ultimate_3c_plus");
    _ = link.poll();
    link.disconnect();
    link.connect(.@"8bitdo_ultimate_3c_plus");
    try std.testing.expectEqual(null, link.poll());
    try std.testing.expectEqual(Buttons{}, link.poll());
}
