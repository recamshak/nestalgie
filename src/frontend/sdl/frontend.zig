const nestalgie = @import("nestalgie");
const Display = @import("./display.zig");
const Audio = @import("./audio.zig");
const c = @cImport({
    @cInclude("SDL3/SDL.h");
});

const Self = @This();

palette: [64]u32 = Display.palette,
display: Display = .{},
audio: Audio = .{},
keyboard_state: [*c]const bool = undefined,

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

pub fn fetchController1(self: *Self) nestalgie.Controller.Status {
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
