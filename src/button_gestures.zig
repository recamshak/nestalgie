//! Turns the controller status of each frame into what the game and the menu screens act on.
const Controller = @import("./controller.zig");

const ButtonGestures = @This();

/// The buttons that act on the menu screens when they are released without the other one.
pub const ShortcutButton = enum { select, start };

pub const Frame = struct {
    /// The buttons that are down. Empty while they are hidden and during Select+Start.
    held: Controller.Status,
    /// Set on the release, so that Select+Start does not trigger a shortcut, whichever button is pressed or released first.
    released_shortcut: ?ShortcutButton,
    /// True in every frame in which both buttons are down and not hidden.
    is_select_start_held: bool,
    has_lost_controller: bool,
};

is_controller_connected: bool = false,
/// Hides the buttons until all of them are released.
waiting_for_release: bool = true,
/// The `held` of the last frame that `update` returned.
held: Controller.Status = .{},
/// `held` at the last call of `takePresses`.
held_at_last_take: Controller.Status = .{},
/// The buttons among Select and Start that were down since the last time both were up.
pressed_shortcut_buttons: Controller.Status = .{},

/// Runs once per frame. `status` is null while no controller is connected.
pub fn update(self: *ButtonGestures, status: ?Controller.Status) Frame {
    const was_connected = self.is_controller_connected;
    self.is_controller_connected = status != null;
    if (status == null) self.waitForRelease();

    const buttons = status orelse Controller.Status{};
    if (status != null and buttons == Controller.Status{}) self.waiting_for_release = false;
    self.held = if (self.waiting_for_release) .{} else buttons;

    const released_shortcut = self.updateShortcut();
    const is_select_start_held = self.held.select == 1 and self.held.start == 1;
    if (is_select_start_held) self.held = .{};
    return .{
        .held = self.held,
        .released_shortcut = released_shortcut,
        .is_select_start_held = is_select_start_held,
        .has_lost_controller = was_connected and !self.is_controller_connected,
    };
}

/// Hides the buttons that are down, including their release, until all of them are up. The buttons that `update` already
/// returned for the current frame stay valid.
pub fn waitForRelease(self: *ButtonGestures) void {
    self.waiting_for_release = true;
    self.pressed_shortcut_buttons = .{};
}

/// The buttons of `held` that were not in it at the last call. A button pressed in a frame without a call is returned by
/// the next call if it is still down. Leaves out Select and Start, which act on release.
pub fn takePresses(self: *ButtonGestures) Controller.Status {
    const held: u8 = @bitCast(self.held);
    const held_before: u8 = @bitCast(self.held_at_last_take);
    self.held_at_last_take = self.held;
    var pressed: Controller.Status = @bitCast(held & ~held_before);
    pressed.select = 0;
    pressed.start = 0;
    return pressed;
}

fn updateShortcut(self: *ButtonGestures) ?ShortcutButton {
    const pressed = self.pressed_shortcut_buttons;
    if (self.held.select == 1 or self.held.start == 1) {
        self.pressed_shortcut_buttons = .{ .select = pressed.select | self.held.select, .start = pressed.start | self.held.start };
        return null;
    }
    self.pressed_shortcut_buttons = .{};
    if (pressed.select == pressed.start) return null;
    return if (pressed.select == 1) .select else .start;
}
