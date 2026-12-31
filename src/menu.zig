//! Lists the subfolders and games of a folder and lets the player browse them and pick a game with the controller.
//! It draws text on rows 8 to 231, the area visible on NTSC.
const std = @import("std");
const ButtonGestures = @import("./button_gestures.zig");
const Controller = @import("./controller.zig");
const font = @import("./font.zig");
const frontend_contract = @import("./frontend.zig");
const FolderListing = frontend_contract.FolderListing;
const text_grid = @import("./text_grid.zig");
const line_length = text_grid.line_length;

const Menu = @This();

const title_line = 0;
const first_entry_line = 2;
const bottom_line = text_grid.bottom_line;
const save_hint_line = bottom_line - 1;
const separator_line = save_hint_line - 1;
const page_size = separator_line - first_entry_line;
/// A UTF-8 character takes up to 4 bytes.
const max_line_bytes = 4 * line_length;

const game_extension = ".nes";

/// The starting folder. The player cannot browse above it.
pub const Folder = struct {
    /// Passed to `Frontend.listFolder`. The path of an entry is this path, a `/` and the name of the entry.
    path: []const u8,
    /// Shown as the title of the menu in this folder.
    name: []const u8,
};

/// What the game list or the save browser asks `MainLoop` for. The slices are valid until the next `update` of the
/// screen or until it closes.
pub const Request = union(enum) {
    none,
    start_game: struct {
        path: []const u8,
        /// The game starts from a cold start without a save.
        save: ?[]const u8 = null,
    },
    save_running_game,
    /// Path of the game whose saves to browse.
    browse_saves: []const u8,
    close_save_browser,
};

const Entry = union(enum) {
    folder: []const u8,
    /// File name.
    game: []const u8,
};

allocator: std.mem.Allocator,
starting_folder: Folder,
/// Path of the current folder, including the path of the starting folder. Empty in the starting folder.
subfolder_path: std.ArrayList(u8) = .empty,
/// Holds the path of the last `Request`.
requested_path: std.ArrayList(u8) = .empty,
listing: FolderListing,
folder_failed: bool = false,
/// Replaces the button hints while a controller is connected, until the player presses another button.
message: ?Line = null,
/// Holds the text of `message` after a save.
saved_message_buffer: ["Saved ".len + max_line_bytes + " #".len + std.fmt.count("{d}", .{std.math.maxInt(u32)})]u8 = undefined,
selected: usize = 0,
first_visible: usize = 0,
/// Whether there is a running game to resume or save.
is_game_loaded: bool = false,

/// The slices of `starting_folder` must outlive the menu.
pub fn init(allocator: std.mem.Allocator, starting_folder: Folder) Menu {
    return .{ .allocator = allocator, .starting_folder = starting_folder, .listing = .init(allocator) };
}

pub fn deinit(self: *Menu) void {
    self.listing.deinit();
    self.subfolder_path.deinit(self.allocator);
    self.requested_path.deinit(self.allocator);
}

/// The path of the folder the menu shows. Valid until the player enters or leaves a folder.
fn currentPath(self: *const Menu) []const u8 {
    return if (self.inSubfolder()) self.subfolder_path.items else self.starting_folder.path;
}

const OpenOptions = struct {
    highlighted_game_path: ?[]const u8,
    is_game_loaded: bool,
};

/// Shows the starting folder without a game to highlight, or if the folder of the game is outside it or cannot be read.
pub fn open(self: *Menu, frontend: anytype, options: OpenOptions) void {
    self.subfolder_path.clearRetainingCapacity();
    self.is_game_loaded = options.is_game_loaded;
    if (options.highlighted_game_path) |path| self.enterFolderOf(path) catch |err| {
        std.log.warn("cannot open the folder of '{s}': {t}", .{ path, err });
    };
    self.load(frontend);
    if (self.folder_failed and self.inSubfolder()) {
        self.subfolder_path.clearRetainingCapacity();
        self.load(frontend);
    }
    if (options.highlighted_game_path) |path| self.selectGame(path);
}

fn enterFolderOf(self: *Menu, game_path: []const u8) !void {
    const folder_path = std.fs.path.dirnamePosix(game_path) orelse return;
    const path_in_starting_folder = std.mem.cutPrefix(u8, folder_path, self.starting_folder.path) orelse return;
    if (!std.mem.startsWith(u8, path_in_starting_folder, "/")) return;
    try self.subfolder_path.appendSlice(self.allocator, folder_path);
}

/// Keeps the selection if the current folder does not list the game.
fn selectGame(self: *Menu, path: []const u8) void {
    const folder_path = std.fs.path.dirnamePosix(path) orelse return;
    if (!std.mem.eql(u8, folder_path, self.currentPath())) return;
    const file_name = std.fs.path.basenamePosix(path);
    for (self.listing.files.items, self.listing.folders.items.len..) |listed_name, index| {
        if (!std.mem.eql(u8, listed_name, file_name)) continue;
        self.selected = index;
        self.scrollToSelected();
        return;
    }
}

fn scrollToSelected(self: *Menu) void {
    self.first_visible = std.math.clamp(self.first_visible, (self.selected + 1) -| page_size, self.selected);
}

/// Reads the current folder and selects its first entry.
fn load(self: *Menu, frontend: anytype) void {
    self.listing.clear();
    self.selected = 0;
    self.first_visible = 0;
    self.folder_failed = false;
    self.message = null;
    frontend.listFolder(self.currentPath(), &self.listing) catch |err| {
        std.log.warn("cannot read the folder '{s}': {t}", .{ self.currentPath(), err });
        self.listing.clear();
        self.folder_failed = true;
        return;
    };
    self.listing.filterFiles(isGame);
    self.listing.filterFolders(isVisible);
    // The code of `std.mem.sort` takes about 18 KB of the internal RAM of the ESP32-S3.
    std.sort.heap([]const u8, self.listing.folders.items, @as(usize, 0), isListedBefore);
    std.sort.heap([]const u8, self.listing.files.items, game_extension.len, isListedBefore);
}

/// File name of the highlighted game, or null if a game is not highlighted. Valid until the next `load`.
fn selectedGame(self: *const Menu) ?[]const u8 {
    if (self.entryCount() == 0) return null;
    return switch (self.entry(self.selected)) {
        .game => |file_name| file_name,
        .folder => null,
    };
}

pub fn showSaved(self: *Menu, game_name: []const u8, number: u32) void {
    const buffer = &self.saved_message_buffer;
    const shown_name = game_name[0..@min(game_name.len, max_line_bytes)];
    const text = std.fmt.bufPrint(buffer, "Saved {s}", .{shown_name}) catch unreachable;
    const suffix = std.fmt.bufPrint(buffer[text.len..], " #{d}", .{number}) catch unreachable;
    self.message = .{ .text = text, .suffix = suffix };
}

pub fn showSaveError(self: *Menu, err: anyerror) void {
    self.message = .{ .text = if (err == error.SdCardFull) "SD card full" else "Cannot save" };
}

/// Shows the button hints again.
pub fn clearMessage(self: *Menu) void {
    self.message = null;
}

/// Shows why a game or a save cannot be started.
pub fn showStartError(self: *Menu, err: anyerror) void {
    self.message = .{ .text = startErrorMessage(err) };
}

/// Fits in one line.
pub fn startErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.UnsupportedMapper => "Unsupported mapper",
        error.UnsupportedTrainer => "Unsupported trainer",
        error.MissingMagicNumber => "Not an iNES file",
        error.TruncatedRom => "Incomplete file",
        error.MissingPrgRom => "No program in this file",
        error.OutOfMemory => "Not enough memory",
        error.NoSaves => "No saves for this game",
        error.Damaged => "Damaged save",
        error.IncompatibleVersion => "Save of another version",
        error.WrongGame => "Save of another game",
        else => "Cannot read file",
    };
}

/// Runs once per frame. `released` is the shortcut button released in this frame.
pub fn update(self: *Menu, frontend: anytype, gestures: *ButtonGestures, released: ?ButtonGestures.ShortcutButton) Request {
    return self.handleButtons(frontend, gestures, released) catch |err| {
        self.showStartError(err);
        return .none;
    };
}

fn handleButtons(self: *Menu, frontend: anytype, gestures: *ButtonGestures, released: ?ButtonGestures.ShortcutButton) !Request {
    if (released) |button| {
        const request = try self.shortcutRequest(button);
        // The presses of this frame are not taken, so they act in the next frame if they are still down.
        if (request != .none) return request;
    }
    return self.handlePresses(frontend, gestures.takePresses());
}

fn shortcutRequest(self: *Menu, released: ButtonGestures.ShortcutButton) !Request {
    return switch (released) {
        .select => if (self.is_game_loaded) .save_running_game else .none,
        .start => if (self.selectedGame()) |file_name| .{ .browse_saves = try self.requestedPath(file_name) } else .none,
    };
}

fn requestedPath(self: *Menu, file_name: []const u8) ![]const u8 {
    self.requested_path.clearRetainingCapacity();
    try self.requested_path.print(self.allocator, "{s}/{s}", .{ self.currentPath(), file_name });
    return self.requested_path.items;
}

fn handlePresses(self: *Menu, frontend: anytype, pressed: Controller.Status) !Request {
    if (pressed == Controller.Status{}) return .none;
    self.message = null;
    if (self.folder_failed and pressed.a == 1) {
        self.load(frontend);
        return .none;
    }
    if (pressed.b == 1 and self.inSubfolder()) {
        self.leaveSubfolder();
        self.load(frontend);
        return .none;
    }
    const count = self.entryCount();
    if (count == 0) return .none;

    if (pressed.a == 1) switch (self.entry(self.selected)) {
        .game => |file_name| return .{ .start_game = .{ .path = try self.requestedPath(file_name) } },
        .folder => |name| {
            try self.enterSubfolder(name);
            self.load(frontend);
            return .none;
        },
    };

    const last = count - 1;
    const last_first_visible = count -| page_size;
    if (pressed.up == 1) self.selected -|= 1;
    if (pressed.down == 1) self.selected = @min(self.selected + 1, last);
    if (pressed.left == 1) {
        self.selected -|= page_size;
        self.first_visible -|= page_size;
    }
    if (pressed.right == 1) {
        self.selected = @min(self.selected + page_size, last);
        self.first_visible = @min(self.first_visible + page_size, last_first_visible);
    }
    self.scrollToSelected();
    return .none;
}

fn inSubfolder(self: *const Menu) bool {
    return self.subfolder_path.items.len > 0;
}

fn enterSubfolder(self: *Menu, name: []const u8) !void {
    const parent = if (self.inSubfolder()) "" else self.starting_folder.path;
    try self.subfolder_path.ensureUnusedCapacity(self.allocator, parent.len + 1 + name.len);
    self.subfolder_path.appendSliceAssumeCapacity(parent);
    self.subfolder_path.appendAssumeCapacity('/');
    self.subfolder_path.appendSliceAssumeCapacity(name);
}

fn leaveSubfolder(self: *Menu) void {
    const parent_length = std.mem.lastIndexOfScalar(u8, self.subfolder_path.items, '/').?;
    const parent_is_starting_folder = parent_length == self.starting_folder.path.len;
    self.subfolder_path.shrinkRetainingCapacity(if (parent_is_starting_folder) 0 else parent_length);
}

fn title(self: *const Menu) []const u8 {
    return if (self.inSubfolder()) std.fs.path.basenamePosix(self.subfolder_path.items) else self.starting_folder.name;
}

fn entryCount(self: *const Menu) usize {
    return self.listing.folders.items.len + self.listing.files.items.len;
}

/// Folders come before games.
fn entry(self: *const Menu, index: usize) Entry {
    const folders = self.listing.folders.items;
    if (index < folders.len) return .{ .folder = folders[index] };
    return .{ .game = self.listing.files.items[index - folders.len] };
}

fn isGame(file_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(file_name), game_extension);
}

fn isVisible(folder_name: []const u8) bool {
    return folder_name[0] != '.';
}

/// Ignores the last `extension_length` bytes, which are not displayed.
fn isListedBefore(extension_length: usize, a: []const u8, b: []const u8) bool {
    return switch (std.ascii.orderIgnoreCase(a[0 .. a.len - extension_length], b[0 .. b.len - extension_length])) {
        .lt => true,
        .gt => false,
        // Folders have no defined order, so names that differ only in case need a fixed one.
        .eq => std.mem.lessThan(u8, a, b),
    };
}

const Line = struct {
    text: []const u8 = "",
    /// Follows the text, which is cut off to leave room for it.
    suffix: []const u8 = "",
    highlighted: bool = false,
    /// NES color index of the text, or of the background of a highlighted line.
    color: u8 = text_grid.white,
};

fn line(self: *const Menu, index: usize, controller_connected: bool) Line {
    const count = self.entryCount();
    return switch (index) {
        title_line => .{ .text = self.title() },
        first_entry_line...separator_line - 1 => {
            const row = index - first_entry_line;
            const entry_index = self.first_visible + row;
            if (entry_index < count) {
                const highlighted = entry_index == self.selected;
                return switch (self.entry(entry_index)) {
                    .folder => |name| .{ .text = name, .suffix = "/", .highlighted = highlighted },
                    .game => |name| .{ .text = name[0 .. name.len - game_extension.len], .highlighted = highlighted },
                };
            }
            if (row == 0 and !self.folder_failed) return .{ .text = "No .nes files in this folder" };
            return .{};
        },
        save_hint_line => .{ .text = self.saveHints(), .color = text_grid.hint_color },
        bottom_line => if (controller_connected)
            self.message orelse .{ .text = self.hints(), .color = text_grid.hint_color }
        else
            .{ .text = "No controller connected" },
        else => .{},
    };
}

fn saveHints(self: *const Menu) []const u8 {
    if (self.selectedGame() == null) return if (self.is_game_loaded) "Sel:save" else "";
    return if (self.is_game_loaded) "Sel:save  Start:saves" else "Start:saves";
}

fn hints(self: *const Menu) []const u8 {
    const in_subfolder = self.inSubfolder();
    if (self.folder_failed) return if (in_subfolder) "Cannot read  A: retry  B: up" else "Cannot read folder  A: retry";
    if (self.is_game_loaded) {
        // The full hint only fits in a line with less spacing and without the page buttons.
        if (self.entryCount() == 0) return if (in_subfolder) "B:up Sel+Start:resume" else "Sel+Start:resume";
        return switch (self.entry(self.selected)) {
            .folder => if (in_subfolder) "A:open B:up Sel+Start:resume" else "A:open Sel+Start:resume",
            .game => if (in_subfolder) "A:start B:up Sel+Start:resume" else "A:start Sel+Start:resume",
        };
    }
    if (self.entryCount() == 0) return if (in_subfolder) "B: up" else "";
    return switch (self.entry(self.selected)) {
        .folder => if (in_subfolder) "A: open  B: up  L/R: page" else "A: open  L/R: page",
        .game => if (in_subfolder) "A: start  B: up  L/R: page" else "A: start  L/R: page",
    };
}

/// Draws the visible scanlines of one frame through the scanline functions of `frontend`.
pub fn draw(self: *const Menu, frontend: anytype, controller_connected: bool) void {
    const visible = frontend_contract.visibleScanlineRange(@TypeOf(frontend.*));
    const background = frontend.palette[text_grid.black];
    for (0..text_grid.margin) |y| if (visible.contains(@intCast(y))) drawBlankScanline(frontend, @intCast(y));
    for (0..text_grid.line_count) |index| {
        const content = self.line(index, controller_connected);
        const chars = printable(content.text, content.suffix);
        const color = frontend.palette[content.color];
        const ink, const paper = if (content.highlighted) .{ background, color } else .{ color, background };
        for (0..font.glyph_size) |glyph_row| {
            const y: u8 = @intCast(text_grid.margin + index * font.glyph_size + glyph_row);
            if (!visible.contains(y)) continue;
            const pixels = frontend.beginScanline(y);
            @memset(pixels, background);
            text_grid.drawGlyphRow(pixels, &chars, glyph_row, ink, paper);
            frontend.endScanline(y);
        }
    }
    for (text_grid.screen_height - text_grid.margin..text_grid.screen_height) |y| if (visible.contains(@intCast(y))) drawBlankScanline(frontend, @intCast(y));
}

fn drawBlankScanline(frontend: anytype, y: u8) void {
    @memset(frontend.beginScanline(y), frontend.palette[text_grid.black]);
    frontend.endScanline(y);
}

/// The start of the UTF-8 `text`, then the ASCII `suffix`, padded with spaces. Every character of `text` without a
/// glyph, and every byte that is not valid UTF-8, becomes one `?`.
fn printable(text: []const u8, suffix: []const u8) [line_length]u8 {
    var chars: [line_length]u8 = @splat(' ');
    var rest = text;
    var length: usize = 0;
    while (rest.len > 0 and length < line_length - suffix.len) : (length += 1) {
        chars[length] = if (font.isPrintable(rest[0])) rest[0] else '?';
        rest = rest[characterLength(rest)..];
    }
    @memcpy(chars[length..][0..suffix.len], suffix);
    return chars;
}

fn characterLength(text: []const u8) usize {
    const length = std.unicode.utf8ByteSequenceLength(text[0]) catch return 1;
    if (length > text.len or !std.unicode.utf8ValidateSlice(text[0..length])) return 1;
    return length;
}
