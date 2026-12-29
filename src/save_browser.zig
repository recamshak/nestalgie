//! Shows the saves of one game as full-size screenshots and lets the player load or delete them with the controller.
//! It holds only the displayed save in memory.
const std = @import("std");
const Controller = @import("./controller.zig");
const SaveFolder = @import("./save_folder.zig");
const save_file = @import("./save_file.zig");
const screenshot_view = @import("./screenshot_view.zig");
const ShortcutButton = Controller.ShortcutButton;
const startErrorMessage = @import("./menu.zig").startErrorMessage;
const text_grid = @import("./text_grid.zig");

const SaveBrowser = @This();

pub const Action = enum {
    none,
    /// Hides the buttons that are still down, so that their release does nothing either.
    wait_for_release,
    close,
    load,
};

allocator: std.mem.Allocator,
rom_path: []const u8,
rom_crc32: u32,
folder: SaveFolder,
/// Newest first. Empty only once `update` has returned `close` for the deletion of the last save.
numbers: std.ArrayList(u32),
displayed: usize = 0,
/// The contents of the displayed save. Empty if it cannot be read.
save: []const u8 = &.{},
/// Points into `save`.
screenshot: ?*const save_file.Screenshot = null,
/// Why the displayed save cannot be loaded.
save_error: ?anyerror = null,
/// Why the last attempt to load or delete the displayed save failed.
failure_message: ?[]const u8 = null,
is_confirming_deletion: bool = false,
previous_buttons: Controller.Status = .{},

/// Shows the newest save. Returns `error.NoSaves` if the game has none.
pub fn init(frontend: anytype, allocator: std.mem.Allocator, rom_path: []const u8) !SaveBrowser {
    const folder: SaveFolder = try .init(allocator, rom_path);
    errdefer folder.deinit();
    const numbers = try folder.listNumbers(frontend);
    errdefer allocator.free(numbers);
    if (numbers.len == 0) return error.NoSaves;
    const rom_crc32 = try readRomCrc32(frontend, allocator, rom_path);

    var self: SaveBrowser = .{
        .allocator = allocator,
        .rom_path = try allocator.dupe(u8, rom_path),
        .rom_crc32 = rom_crc32,
        .folder = folder,
        .numbers = .fromOwnedSlice(numbers),
    };
    self.readDisplayedSave(frontend);
    return self;
}

pub fn deinit(self: *SaveBrowser) void {
    self.allocator.free(self.save);
    self.numbers.deinit(self.allocator);
    self.folder.deinit();
    self.allocator.free(self.rom_path);
}

fn readRomCrc32(frontend: anytype, allocator: std.mem.Allocator, rom_path: []const u8) !u32 {
    const rom = try frontend.readFile(rom_path, allocator);
    defer allocator.free(rom);
    return save_file.romCrc32(rom);
}

/// Runs once per frame. `MainLoop` detects the release of Select and Start.
pub fn update(self: *SaveBrowser, frontend: anytype, buttons: Controller.Status, released: ?ShortcutButton) Action {
    const pressed = buttons.pressedSince(self.previous_buttons);
    self.previous_buttons = buttons;
    if (self.is_confirming_deletion) return self.updateConfirmation(frontend, pressed);
    if (released) |button| switch (button) {
        .select => {
            self.failure_message = null;
            self.is_confirming_deletion = true;
            return .none;
        },
        .start => return self.loadAction(),
    };
    if (pressed.b == 1) return .close;
    if (pressed.a == 1) return self.loadAction();
    if (pressed.up == 1 and self.displayed > 0) {
        self.display(frontend, self.displayed - 1);
    } else if (pressed.down == 1 and self.displayed + 1 < self.numbers.items.len) {
        self.display(frontend, self.displayed + 1);
    }
    return .none;
}

fn updateConfirmation(self: *SaveBrowser, frontend: anytype, pressed: Controller.Status) Action {
    if (pressed.a == 0 and pressed.b == 0) return .none;
    self.is_confirming_deletion = false;
    return if (pressed.b == 1) .wait_for_release else self.deleteDisplayedSave(frontend);
}

fn deleteDisplayedSave(self: *SaveBrowser, frontend: anytype) Action {
    const number = self.numbers.items[self.displayed];
    self.folder.delete(frontend, number) catch |err| {
        std.log.warn("cannot delete save {d} of '{s}': {t}", .{ number, self.rom_path, err });
        self.failure_message = "Cannot delete";
        return .wait_for_release;
    };
    _ = self.numbers.orderedRemove(self.displayed);
    if (self.numbers.items.len == 0) return .close;
    self.display(frontend, @min(self.displayed, self.numbers.items.len - 1));
    return .wait_for_release;
}

fn loadAction(self: *const SaveBrowser) Action {
    return if (self.save_error == null) .load else .none;
}

pub fn showStartError(self: *SaveBrowser, err: anyerror) void {
    self.failure_message = startErrorMessage(err);
}

fn display(self: *SaveBrowser, frontend: anytype, index: usize) void {
    self.allocator.free(self.save);
    self.save = &.{};
    self.screenshot = null;
    self.save_error = null;
    self.failure_message = null;
    self.displayed = index;
    self.readDisplayedSave(frontend);
}

fn readDisplayedSave(self: *SaveBrowser, frontend: anytype) void {
    const number = self.numbers.items[self.displayed];
    self.save = self.folder.read(frontend, number) catch |err| return self.rejectSave(err);
    self.screenshot = save_file.readScreenshot(self.save) catch null;
    _ = save_file.open(self.save, self.rom_crc32) catch |err| return self.rejectSave(err);
}

fn rejectSave(self: *SaveBrowser, err: anyerror) void {
    std.log.warn("cannot use save {d} of '{s}': {t}", .{ self.numbers.items[self.displayed], self.rom_path, err });
    self.save_error = err;
}

pub fn draw(self: *const SaveBrowser, frontend: anytype, controller_connected: bool, is_game_loaded: bool) void {
    var top_buffer: [text_grid.line_length]u8 = undefined;
    const top_text = std.fmt.bufPrint(&top_buffer, "{d}/{d}{s}", .{
        self.displayed + 1,
        self.numbers.items.len,
        if (self.is_confirming_deletion) "" else "  Sel:delete",
    }) catch unreachable;
    screenshot_view.draw(frontend, self.screenshot, &.{
        .{ .line = 0, .chars = top_text },
        .{ .line = text_grid.bottom_line, .chars = self.bottomText(controller_connected, is_game_loaded) },
    });
}

fn bottomText(self: *const SaveBrowser, controller_connected: bool, is_game_loaded: bool) []const u8 {
    if (!controller_connected) return "No controller connected";
    if (self.is_confirming_deletion) return "Delete this save?  A:yes B:no";
    if (self.failure_message) |message| return message;
    if (self.save_error) |err| return startErrorMessage(err);
    return if (is_game_loaded) "A:load B:back Sel+Start:resume" else "A: load  B: back  U/D: browse";
}
