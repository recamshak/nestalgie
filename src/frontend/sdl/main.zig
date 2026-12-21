const std = @import("std");
const nestalgie = @import("nestalgie");
const Display = @import("./display.zig");
const Frontend = @import("./frontend.zig");
const Audio = @import("./audio.zig");
const c = @cImport({
    @cInclude("SDL3/SDL.h");
});

const allocator = std.heap.c_allocator;
var frontend: Frontend = .{};
var cartridge_memory: nestalgie.Cartridge.Memory = .{};
var nes: nestalgie.Nes.Nes(Frontend) = undefined;

pub const std_options: std.Options = .{ .log_level = .info };

pub fn main(init: std.process.Init) !void {
    frontend.display = try Display.init();
    defer frontend.display.deinit();
    frontend.keyboard_state = c.SDL_GetKeyboardState(0);

    try frontend.audio.init();

    const filepath = std.mem.span(init.minimal.args.vector[1]);
    const rom = try std.Io.Dir.cwd().readFileAlloc(init.io, filepath, allocator, std.Io.Limit.limited(512 * 1024));
    defer allocator.free(rom);

    nes.init(&frontend, try nestalgie.Cartridge.load(rom, &cartridge_memory), .{
        .sample_rate = Audio.sample_rate,
        .buffer = &frontend.audio.buffer,
    });

    var running = true;
    while (running) {
        nes.run_one_frame();
        frontend.display.render() catch unreachable;

        var event: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&event)) {
            switch (event.type) {
                c.SDL_EVENT_QUIT => {
                    running = false;
                },
                c.SDL_EVENT_KEY_UP => {
                    if (event.key.scancode == c.SDL_SCANCODE_Y) {
                        var filename_buffer: [64]u8 = undefined;
                        var ts = std.Io.Timestamp.now(init.io, std.Io.Clock.real);
                        const filename = try std.fmt.bufPrintZ(&filename_buffer, "screenshot-{}.{d:0>6}.bmp", .{ ts.toSeconds(), @as(u32, @intCast(ts.toMicroseconds())) });
                        const s = c.SDL_CreateSurfaceFrom(256, 240, c.SDL_PIXELFORMAT_XBGR8888, &frontend.display.frame_buffer, 256 * 4);
                        _ = c.SDL_SaveBMP(s, filename);
                    }
                },
                else => {},
            }
        }
    }
}
