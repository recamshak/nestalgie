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

    nes.run();
}

test {
    _ = Display;
}
