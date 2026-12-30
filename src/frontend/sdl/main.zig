const std = @import("std");
const nestalgie = @import("nestalgie");
const Display = @import("./display.zig");
const Frontend = @import("./frontend.zig");
const Audio = @import("./audio.zig");
const c = @import("sdl");

const allocator = std.heap.c_allocator;
var frontend: Frontend = .{};
var main_loop: nestalgie.MainLoop(Frontend) = undefined;

pub const std_options: std.Options = .{ .log_level = .info };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len > 2) std.process.fatal("usage: nestalgie [rom.nes]", .{});

    frontend.io = init.io;
    frontend.display = try Display.init();
    defer frontend.display.deinit();
    frontend.keyboard_state = c.SDL_GetKeyboardState(0);

    try frontend.audio.init();

    const folder_name = workingDirectoryName(init.io, arena);
    main_loop.init(&frontend, allocator, .{ .path = ".", .name = folder_name }, .init(&frontend, Audio.sample_rate, &frontend.audio.buffer));
    defer main_loop.deinit();

    if (args.len == 2) {
        main_loop.startGame(try menuPath(arena, args[1])) catch |err| std.process.fatal("cannot start '{s}': {t}", .{ args[1], err });
    } else {
        main_loop.openMenu();
    }
    main_loop.run();
}

/// The menu only finds the running game if its path starts with the path of the starting folder.
fn menuPath(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path) or std.mem.startsWith(u8, path, "./") or std.mem.startsWith(u8, path, "../")) return path;
    return std.mem.concat(arena, u8, &.{ "./", path });
}

/// Falls back to the path in the root folder, and to a dot when the working directory was deleted.
fn workingDirectoryName(io: std.Io, arena: std.mem.Allocator) []const u8 {
    const path = std.process.currentPathAlloc(io, arena) catch return ".";
    const name = std.fs.path.basename(path);
    return if (name.len == 0) path else name;
}

test {
    _ = Display;
    _ = Frontend;
}
