const std = @import("std");
const nestalgie = @import("nestalgie");
const Display = @import("./display.zig");
const Audio = @import("./audio.zig");
const c = @cImport({
    @cInclude("SDL3/SDL.h");
});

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
