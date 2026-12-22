const std = @import("std");
const c = @cImport({
    @cInclude("SDL3/SDL.h");
});

const Self = @This();

pub const palette = generate_palette("./2C02G_wiki.pal");

pub const DisplayError = error{
    InitError,
    DrawError,
    RenderError,
};

window: ?*c.SDL_Window = undefined,
renderer: ?*c.SDL_Renderer = undefined,
screen_texture: ?*c.SDL_Texture = undefined,
frame_buffer: [256 * 240]u32 = @splat(0),

fn generate_palette(comptime path: []const u8) [64]u32 {
    var colors: [64]u32 = undefined;
    const rgb24entries = @embedFile(path);

    for (0..64) |i| {
        colors[i] = @as(u32, @intCast(rgb24entries[i * 3])) |
            @as(u32, @intCast(rgb24entries[(i * 3) + 1])) << 8 |
            @as(u32, @intCast(rgb24entries[(i * 3) + 2])) << 16;
    }
    return colors;
}

pub fn init() !Self {
    var display = Self{};
    if (!c.SDL_Init(c.SDL_INIT_VIDEO)) {
        std.log.err("Couldn't initialize SDL: {s}", .{c.SDL_GetError()});
        return DisplayError.InitError;
    }
    if (!c.SDL_CreateWindowAndRenderer("Nestalgie", 1024, 786, c.SDL_WINDOW_RESIZABLE, &display.window, &display.renderer)) {
        std.log.err("Couldn't create window and renderer: {s}", .{c.SDL_GetError()});
        return DisplayError.InitError;
    }
    errdefer c.SDL_DestroyWindow(display.window);
    errdefer c.SDL_DestroyRenderer(display.renderer);
    // The audio device paces the main loop. VSync would throttle it a second time.
    _ = c.SDL_SetRenderVSync(display.renderer, c.SDL_RENDERER_VSYNC_DISABLED);
    if (!c.SDL_SetRenderLogicalPresentation(display.renderer, 1024, 840, c.SDL_LOGICAL_PRESENTATION_LETTERBOX)) {
        std.log.err("Couldn't setup renderer: {s}", .{c.SDL_GetError()});
        return DisplayError.InitError;
    }
    if (c.SDL_CreateTexture(display.renderer, c.SDL_PIXELFORMAT_XBGR8888, c.SDL_TEXTUREACCESS_STREAMING, 256, 240)) |texture| {
        display.screen_texture = texture;
    } else {
        std.log.err("Couldn't create screen texture: {s}", .{c.SDL_GetError()});
        return DisplayError.InitError;
    }
    _ = c.SDL_SetTextureScaleMode(display.screen_texture, c.SDL_SCALEMODE_NEAREST);
    return display;
}

pub fn saveScreenshot(self: *Self) void {
    var now: c.SDL_Time = 0;
    _ = c.SDL_GetCurrentTime(&now);
    const nanoseconds_per_second = 1_000_000_000;
    var filename_buffer: [64]u8 = undefined;
    const filename = std.fmt.bufPrintZ(&filename_buffer, "screenshot-{}.{d:0>6}.bmp", .{
        @divFloor(now, nanoseconds_per_second),
        @divFloor(@mod(now, nanoseconds_per_second), 1000),
    }) catch unreachable;
    const surface = c.SDL_CreateSurfaceFrom(256, 240, c.SDL_PIXELFORMAT_XBGR8888, &self.frame_buffer, 256 * 4);
    defer c.SDL_DestroySurface(surface);
    if (surface == null or !c.SDL_SaveBMP(surface, filename)) {
        std.log.err("Couldn't save screenshot: {s}", .{c.SDL_GetError()});
    }
}

pub fn deinit(self: *Self) void {
    c.SDL_DestroyTexture(self.screen_texture);
    c.SDL_DestroyRenderer(self.renderer);
    c.SDL_DestroyWindow(self.window);
}

pub fn draw(self: *Self, y: u8, scanline: [256]u32) void {
    @memcpy(self.frame_buffer[@as(usize, y) * 256 .. @as(usize, y + 1) * 256], &scanline);
}

pub fn render(self: *Self) void {
    _ = c.SDL_UpdateTexture(self.screen_texture, null, &self.frame_buffer, 4 * 256);
    _ = c.SDL_RenderTexture(self.renderer, self.screen_texture, null, null);
    _ = c.SDL_RenderPresent(self.renderer);
}
