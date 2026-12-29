const std = @import("std");
const nestalgie = @import("nestalgie");
const Display = @import("./display.zig");
const Audio = @import("./audio.zig");
const c = @import("sdl");

const Self = @This();

/// Larger than any iNES image.
const max_file_size: std.Io.Limit = .limited(8 * 1024 * 1024);

palette: [64]u32 = Display.palette,
display: Display = .{},
audio: Audio = .{},
keyboard_state: [*c]const bool = undefined,
io: std.Io = undefined,

pub fn beginScanline(self: *Self, y: u8) *[256]u32 {
    return self.display.scanline(y);
}

pub fn endScanline(_: *Self, _: u8) void {}

pub fn swapAudioBuffer(self: *Self, filled: []i16) []i16 {
    return self.audio.swapBuffer(filled);
}

pub fn pollInput(self: *Self) nestalgie.LoopControl {
    var event: c.SDL_Event = undefined;
    while (c.SDL_PollEvent(&event)) {
        switch (event.type) {
            c.SDL_EVENT_QUIT => return .stop,
            c.SDL_EVENT_KEY_UP => if (event.key.scancode == c.SDL_SCANCODE_Y) self.display.requestScreenshot(),
            else => {},
        }
    }
    return .keep_running;
}

/// The laptop always has time to draw.
pub fn drawNextFrame(_: *Self) bool {
    return true;
}

pub fn presentFrame(self: *Self) void {
    self.display.render();
}

/// Paths are relative to the working directory.
pub fn listFolder(self: *Self, path: []const u8, listing: *nestalgie.FolderListing) anyerror!void {
    const folder = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
    defer folder.close(self.io);
    var entries = folder.iterate();
    while (try entries.next(self.io)) |entry| {
        const kind = switch (entry.kind) {
            // Some file systems do not report the kind. An entry without a readable target counts as a file, so
            // starting it shows an error.
            .sym_link, .unknown => if (folder.statFile(self.io, entry.name, .{})) |stat| stat.kind else |_| .file,
            else => entry.kind,
        };
        switch (kind) {
            .file => try listing.addFile(entry.name),
            .directory => try listing.addFolder(entry.name),
            else => {},
        }
    }
}

/// Paths are relative to the working directory.
pub fn readFile(self: *Self, path: []const u8, allocator: std.mem.Allocator) anyerror![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(self.io, path, allocator, max_file_size);
}

/// Paths are relative to the working directory.
pub fn writeFile(self: *Self, path: []const u8, contents: []const u8) anyerror!void {
    var file = try std.Io.Dir.cwd().createFileAtomic(self.io, path, .{ .make_path = true });
    defer file.deinit(self.io);
    try file.file.writeStreamingAll(self.io, contents);
    // Without this, a power loss after `link` could leave an incomplete file at `path`.
    try file.file.sync(self.io);
    try file.link(self.io);
}

/// Paths are relative to the working directory.
pub fn deleteFile(self: *Self, path: []const u8) anyerror!void {
    try std.Io.Dir.cwd().deleteFile(self.io, path);
}

pub fn fetchController1(self: *Self) ?nestalgie.Controller.Status {
    const keys = self.keyboard_state;
    return .{
        .a = @intFromBool(keys[c.SDL_SCANCODE_J]),
        .b = @intFromBool(keys[c.SDL_SCANCODE_K]),
        .up = @intFromBool(keys[c.SDL_SCANCODE_W]),
        .down = @intFromBool(keys[c.SDL_SCANCODE_S]),
        .left = @intFromBool(keys[c.SDL_SCANCODE_A]),
        .right = @intFromBool(keys[c.SDL_SCANCODE_D]),
        .select = @intFromBool(keys[c.SDL_SCANCODE_E]),
        .start = @intFromBool(keys[c.SDL_SCANCODE_Q]),
    };
}

test "a written file and its new parent folders are listed and read back, and nothing else is left" {
    var folder = std.testing.tmpDir(.{});
    defer folder.cleanup();
    var frontend: Self = .{ .io = std.testing.io };
    const allocator = std.testing.allocator;
    const saves_path = ".zig-cache/tmp/" ++ folder.sub_path ++ "/.save/a game";
    var listing: nestalgie.FolderListing = .init(allocator);
    defer listing.deinit();
    try std.testing.expectError(error.FileNotFound, frontend.listFolder(saves_path, &listing));

    try frontend.writeFile(saves_path ++ "/1.sav", "contents");

    try frontend.listFolder(saves_path, &listing);
    try std.testing.expectEqual(1, listing.files.items.len);
    try std.testing.expectEqualStrings("1.sav", listing.files.items[0]);
    const contents = try frontend.readFile(saves_path ++ "/1.sav", allocator);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("contents", contents);
}

test "a write to an existing file fails, keeps it and leaves no other file" {
    var folder = std.testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    var frontend: Self = .{ .io = std.testing.io };
    const path = ".zig-cache/tmp/" ++ folder.sub_path ++ "/1.sav";
    try frontend.writeFile(path, "first");

    try std.testing.expectError(error.PathAlreadyExists, frontend.writeFile(path, "second"));

    const contents = try frontend.readFile(path, std.testing.allocator);
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualStrings("first", contents);
    var entries = folder.dir.iterate();
    try std.testing.expectEqualStrings("1.sav", (try entries.next(std.testing.io)).?.name);
    try std.testing.expectEqual(null, try entries.next(std.testing.io));
}
