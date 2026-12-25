//! Lists the games of a folder and lets the player pick one with the controller.
//! It draws text on rows 8 to 231, the area visible on NTSC.
const std = @import("std");
const Controller = @import("./controller.zig");
const font = @import("./font.zig");
const FolderListing = @import("./frontend.zig").FolderListing;

const Menu = @This();

const screen_width = 256;
const screen_height = 240;
const margin = 8;
const line_length = (screen_width - 2 * margin) / font.glyph_size;
const line_count = (screen_height - 2 * margin) / font.glyph_size;
const title_line = 0;
const first_entry_line = 2;
const bottom_line = line_count - 1;
const page_size = bottom_line - 1 - first_entry_line;

const black = 0x0F;
const white = 0x30;

const game_extension = ".nes";

pub const Folder = struct {
    /// Passed to `Frontend.listFolder`. The path of a file is this path, a `/` and the file name.
    path: []const u8,
    /// Shown as the title of the menu.
    name: []const u8,
};

pub const Action = union(enum) {
    none,
    reload,
    /// File name of the game to start. Valid until the next `load`.
    start: []const u8,
};

folder: Folder,
listing: FolderListing,
folder_failed: bool = false,
/// Replaces the button hints.
error_message: ?[]const u8 = null,
selected: usize = 0,
first_visible: usize = 0,
/// Starts with every button down, so a button already held when the menu opens has to be pressed again.
previous_buttons: Controller.Status = @bitCast(@as(u8, 0xFF)),

/// The slices of `folder` must outlive the menu.
pub fn init(allocator: std.mem.Allocator, folder: Folder) Menu {
    return .{ .folder = folder, .listing = .init(allocator) };
}

pub fn deinit(self: *Menu) void {
    self.listing.deinit();
}

/// Reads the folder and selects its first game.
pub fn load(self: *Menu, frontend: anytype) void {
    self.listing.clear();
    self.selected = 0;
    self.first_visible = 0;
    self.folder_failed = false;
    self.error_message = null;
    frontend.listFolder(self.folder.path, &self.listing) catch |err| {
        std.log.warn("cannot read the folder '{s}': {t}", .{ self.folder.path, err });
        self.listing.clear();
        self.folder_failed = true;
        self.error_message = "Cannot read folder  A: retry";
        return;
    };
    self.keepGames();
}

pub fn showStartError(self: *Menu, err: anyerror) void {
    self.error_message = switch (err) {
        error.UnsupportedMapper => "Unsupported mapper",
        error.UnsupportedTrainer => "Unsupported trainer",
        error.MissingMagicNumber => "Not an iNES file",
        error.TruncatedRom => "Incomplete file",
        error.MissingPrgRom => "No program in this file",
        error.OutOfMemory => "Not enough memory",
        else => "Cannot read file",
    };
}

/// Runs once per frame.
pub fn update(self: *Menu, buttons: Controller.Status) Action {
    const pressed_bits = @as(u8, @bitCast(buttons)) & ~@as(u8, @bitCast(self.previous_buttons));
    self.previous_buttons = buttons;
    const pressed: Controller.Status = @bitCast(pressed_bits);

    if (self.folder_failed) return if (pressed.a == 1) .reload else .none;
    const games = self.listing.files.items;
    if (games.len == 0 or pressed_bits == 0) return .none;

    self.error_message = null;
    if (pressed.a == 1) return .{ .start = games[self.selected] };

    const last = games.len - 1;
    const last_first_visible = games.len -| page_size;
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
    self.first_visible = std.math.clamp(self.first_visible, (self.selected + 1) -| page_size, self.selected);
    return .none;
}

fn keepGames(self: *Menu) void {
    const files = &self.listing.files;
    var game_count: usize = 0;
    for (files.items) |name| {
        if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(name), game_extension)) continue;
        files.items[game_count] = name;
        game_count += 1;
    }
    files.shrinkRetainingCapacity(game_count);
    std.mem.sort([]const u8, files.items, {}, isListedBefore);
}

fn isListedBefore(_: void, a: []const u8, b: []const u8) bool {
    return switch (std.ascii.orderIgnoreCase(displayName(a), displayName(b))) {
        .lt => true,
        .gt => false,
        // Folders have no defined order, so names that differ only in case need a fixed one.
        .eq => std.mem.lessThan(u8, a, b),
    };
}

fn displayName(file_name: []const u8) []const u8 {
    return file_name[0 .. file_name.len - game_extension.len];
}

const Line = struct {
    text: []const u8 = "",
    highlighted: bool = false,
};

fn line(self: *const Menu, index: usize) Line {
    const games = self.listing.files.items;
    return switch (index) {
        title_line => .{ .text = self.folder.name },
        first_entry_line...first_entry_line + page_size - 1 => {
            const row = index - first_entry_line;
            const game = self.first_visible + row;
            if (game < games.len) return .{ .text = displayName(games[game]), .highlighted = game == self.selected };
            if (row == 0 and !self.folder_failed) return .{ .text = "No .nes files in this folder" };
            return .{};
        },
        bottom_line => .{
            .text = self.error_message orelse if (games.len == 0) "" else "A: start  Left/Right: page",
        },
        else => .{},
    };
}

/// Draws one frame through the scanline functions of `frontend`.
pub fn draw(self: *const Menu, frontend: anytype) void {
    const background = frontend.palette[black];
    for (0..margin) |y| drawBlankScanline(frontend, y);
    for (0..line_count) |index| {
        const content = self.line(index);
        const chars = printable(content.text);
        const colors = if (content.highlighted)
            .{ frontend.palette[white], background }
        else
            .{ background, frontend.palette[white] };
        for (0..font.glyph_size) |glyph_row| {
            const y: u8 = @intCast(margin + index * font.glyph_size + glyph_row);
            const pixels = frontend.beginScanline(y);
            @memset(pixels[0..margin], background);
            for (chars, 0..) |char, column| {
                const bits = font.glyph(char)[glyph_row];
                const cell = pixels[margin + column * font.glyph_size ..][0..font.glyph_size];
                for (cell, 0..) |*pixel, x| {
                    pixel.* = if (bits >> @intCast(x) & 1 == 1) colors[1] else colors[0];
                }
            }
            @memset(pixels[screen_width - margin ..], background);
            frontend.endScanline(y);
        }
    }
    for (screen_height - margin..screen_height) |y| drawBlankScanline(frontend, y);
}

fn drawBlankScanline(frontend: anytype, y: usize) void {
    @memset(frontend.beginScanline(@intCast(y)), frontend.palette[black]);
    frontend.endScanline(@intCast(y));
}

/// The start of the UTF-8 `text`, padded with spaces. Every character without a glyph, and every byte that is
/// not valid UTF-8, becomes one `?`.
fn printable(text: []const u8) [line_length]u8 {
    var chars: [line_length]u8 = @splat(' ');
    var rest = text;
    for (&chars) |*char| {
        if (rest.len == 0) break;
        char.* = if (font.isPrintable(rest[0])) rest[0] else '?';
        rest = rest[characterLength(rest)..];
    }
    return chars;
}

fn characterLength(text: []const u8) usize {
    const length = std.unicode.utf8ByteSequenceLength(text[0]) catch return 1;
    if (length > text.len or !std.unicode.utf8ValidateSlice(text[0..length])) return 1;
    return length;
}
