//! Shows the saves of one game as full-size screenshots and lets the player load or delete them with the controller.
//! It holds only the displayed save in memory.
const std = @import("std");
const ButtonGestures = @import("./button_gestures.zig");
const Cartridge = @import("./cartridge.zig").Cartridge;
const Nes = @import("./nes.zig").Nes;
const SaveFolder = @import("./save_folder.zig");
const save_file = @import("./save_file.zig");
const screenshot_view = @import("./screenshot_view.zig");
const startErrorMessage = @import("./menu.zig").startErrorMessage;
const text_grid = @import("./text_grid.zig");

const SaveBrowser = @This();

pub const Action = enum {
    none,
    close,
    load,
};

allocator: std.mem.Allocator,
rom_path: []const u8,
game: save_file.Game,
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

/// Shows the newest save. Returns `error.NoSaves` if the game has none.
pub fn init(frontend: anytype, allocator: std.mem.Allocator, rom_path: []const u8) !SaveBrowser {
    const folder: SaveFolder = try .init(allocator, rom_path);
    errdefer folder.deinit();
    const numbers = try folder.listNumbers(frontend);
    errdefer allocator.free(numbers);
    if (numbers.len == 0) return error.NoSaves;
    const game = try readGame(frontend, allocator, rom_path);

    var self: SaveBrowser = .{
        .allocator = allocator,
        .rom_path = try allocator.dupe(u8, rom_path),
        .game = game,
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

fn readGame(frontend: anytype, allocator: std.mem.Allocator, rom_path: []const u8) !save_file.Game {
    const rom = try frontend.readFile(rom_path, allocator);
    defer allocator.free(rom);
    return .{
        .rom_crc32 = save_file.romCrc32(rom),
        .save_len = if (Cartridge.mapperOf(rom)) |mapper| Nes(@TypeOf(frontend.*)).saveLen(mapper) else |_| null,
    };
}

/// Runs once per frame. `released` is the shortcut button released in this frame.
pub fn update(self: *SaveBrowser, frontend: anytype, gestures: *ButtonGestures, released: ?ButtonGestures.ShortcutButton) Action {
    const pressed = gestures.takePresses();
    if (self.is_confirming_deletion) {
        if (pressed.a == 0 and pressed.b == 0) return .none;
        self.is_confirming_deletion = false;
        // Select or Start can still be down, and its release must not act on the save.
        gestures.waitForRelease();
        return if (pressed.b == 1) .none else self.deleteDisplayedSave(frontend);
    }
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

fn deleteDisplayedSave(self: *SaveBrowser, frontend: anytype) Action {
    const number = self.numbers.items[self.displayed];
    self.folder.delete(frontend, number) catch |err| {
        std.log.warn("cannot delete save {d} of '{s}': {t}", .{ number, self.rom_path, err });
        self.failure_message = "Cannot delete";
        return .none;
    };
    _ = self.numbers.orderedRemove(self.displayed);
    if (self.numbers.items.len == 0) return .close;
    self.display(frontend, @min(self.displayed, self.numbers.items.len - 1));
    return .none;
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
    _ = save_file.open(self.save, self.game) catch |err| return self.rejectSave(err);
}

fn rejectSave(self: *SaveBrowser, err: anyerror) void {
    std.log.warn("cannot use save {d} of '{s}': {t}", .{ self.numbers.items[self.displayed], self.rom_path, err });
    self.save_error = err;
}

pub fn draw(self: *const SaveBrowser, frontend: anytype, controller_connected: bool, is_game_loaded: bool) void {
    var position_buffer: [text_grid.line_length]u8 = undefined;
    const position = std.fmt.bufPrint(&position_buffer, "{d}/{d}", .{ self.displayed + 1, self.numbers.items.len }) catch unreachable;
    screenshot_view.draw(frontend, self.screenshot, &.{
        .{ .line = 0, .chars = position },
        .{
            .line = 0,
            .column = position.len,
            .chars = if (self.is_confirming_deletion) "" else "  Sel:delete",
            .color = text_grid.hint_color,
        },
        self.bottomText(controller_connected, is_game_loaded),
    });
}

fn bottomText(self: *const SaveBrowser, controller_connected: bool, is_game_loaded: bool) screenshot_view.OverlaidText {
    const line = text_grid.bottom_line;
    if (!controller_connected) return .{ .line = line, .chars = "No controller connected" };
    if (!self.is_confirming_deletion) {
        if (self.failure_message) |message| return .{ .line = line, .chars = message };
        if (self.save_error) |err| return .{ .line = line, .chars = startErrorMessage(err) };
    }
    return .{ .line = line, .chars = self.hints(is_game_loaded), .color = text_grid.hint_color };
}

fn hints(self: *const SaveBrowser, is_game_loaded: bool) []const u8 {
    if (self.is_confirming_deletion) return "Delete this save?  A:yes B:no";
    return if (is_game_loaded) "A:load B:back Sel+Start:resume" else "A: load  B: back  U/D: browse";
}
