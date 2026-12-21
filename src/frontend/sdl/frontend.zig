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

pub fn draw(self: *Self, y: u8, scanline: [256]u32) void {
    self.display.draw(y, scanline);
}

pub fn swapAudioBuffer(self: *Self, filled: []i16) []i16 {
    return self.audio.swapBuffer(filled);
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
