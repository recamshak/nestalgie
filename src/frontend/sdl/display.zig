const std = @import("std");
const nestalgie = @import("nestalgie");
const c = @cImport({
    @cInclude("SDL3/SDL.h");
});

const Self = @This();

pub const palette = toXbgr8888(nestalgie.Palette.colors);

pub const DisplayError = error{
    InitError,
    DrawError,
    RenderError,
};

window: ?*c.SDL_Window = undefined,
renderer: ?*c.SDL_Renderer = undefined,
screen_texture: ?*c.SDL_Texture = undefined,
/// Rows of `screen_texture` while it is locked. `SDL_LockTexture` exposes write-only memory.
locked_texture: ?LockedTexture = null,
screenshot: ScreenshotState = .idle,
/// Receives the scanlines of the frame being captured, because locked texture memory cannot be read back.
screenshot_frame: [height][width]u32 = undefined,

const width = 256;
const height = 240;

const LockedTexture = struct {
    pixels: [*]u8,
    pitch: usize,
};

const ScreenshotState = enum { idle, requested, capturing };

fn toXbgr8888(comptime rgb_colors: [64]nestalgie.Palette.Rgb) [64]u32 {
    var packed_colors: [64]u32 = undefined;
    for (&packed_colors, rgb_colors) |*packed_color, color| {
        packed_color.* = @as(u32, color.r) | @as(u32, color.g) << 8 | @as(u32, color.b) << 16;
    }
    return packed_colors;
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
    if (c.SDL_CreateTexture(display.renderer, c.SDL_PIXELFORMAT_XBGR8888, c.SDL_TEXTUREACCESS_STREAMING, width, height)) |texture| {
        display.screen_texture = texture;
    } else {
        std.log.err("Couldn't create screen texture: {s}", .{c.SDL_GetError()});
        return DisplayError.InitError;
    }
    _ = c.SDL_SetTextureScaleMode(display.screen_texture, c.SDL_SCALEMODE_NEAREST);
    return display;
}

pub fn requestScreenshot(self: *Self) void {
    if (self.screenshot == .idle) self.screenshot = .requested;
}

fn saveScreenshot(self: *Self) void {
    var now: c.SDL_Time = 0;
    _ = c.SDL_GetCurrentTime(&now);
    const nanoseconds_per_second = 1_000_000_000;
    var filename_buffer: [64]u8 = undefined;
    const filename = std.fmt.bufPrintZ(&filename_buffer, "screenshot-{}.{d:0>6}.bmp", .{
        @divFloor(now, nanoseconds_per_second),
        @divFloor(@mod(now, nanoseconds_per_second), 1000),
    }) catch unreachable;
    const surface = c.SDL_CreateSurfaceFrom(width, height, c.SDL_PIXELFORMAT_XBGR8888, &self.screenshot_frame, width * 4);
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

pub fn scanline(self: *Self, y: u8) *[width]u32 {
    if (y == 0 and self.screenshot == .requested) self.screenshot = .capturing;
    if (self.screenshot == .capturing) return &self.screenshot_frame[y];

    const texture = self.locked_texture orelse self.lockTexture();
    return @ptrCast(@alignCast(texture.pixels + @as(usize, y) * texture.pitch));
}

fn lockTexture(self: *Self) LockedTexture {
    var pixels: ?*anyopaque = null;
    var pitch: c_int = 0;
    if (!c.SDL_LockTexture(self.screen_texture, null, &pixels, &pitch)) {
        std.debug.panic("Couldn't lock screen texture: {s}", .{c.SDL_GetError()});
    }
    std.debug.assert(pitch >= width * @sizeOf(u32) and @rem(pitch, @alignOf(u32)) == 0);
    const texture = LockedTexture{ .pixels = @ptrCast(pixels.?), .pitch = @intCast(pitch) };
    self.locked_texture = texture;
    return texture;
}

pub fn render(self: *Self) void {
    if (self.locked_texture != null) {
        c.SDL_UnlockTexture(self.screen_texture);
        self.locked_texture = null;
    }
    if (self.screenshot == .capturing) {
        _ = c.SDL_UpdateTexture(self.screen_texture, null, &self.screenshot_frame, width * 4);
        self.saveScreenshot();
        self.screenshot = .idle;
    }
    _ = c.SDL_RenderTexture(self.renderer, self.screen_texture, null, null);
    _ = c.SDL_RenderPresent(self.renderer);
}

test "palette packs NES colors as XBGR8888" {
    try std.testing.expectEqual(0x000427A9, palette[0x16]);
    try std.testing.expectEqual(0x00FFFFFF, palette[0x30]);
}
