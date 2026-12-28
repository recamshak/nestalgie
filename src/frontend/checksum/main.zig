//! Prints one checksum of the drawn pixels and audio samples of a ROM, and the CPU cycles it ran.
//! `docs/output-checksum.md` describes its use.
const std = @import("std");
const nestalgie = @import("nestalgie");
const Frontend = @import("./frontend.zig");

const sample_rate = 44_100;
const max_rom_size: std.Io.Limit = .limited(1024 * 1024);

var cartridge_memory: nestalgie.Cartridge.Memory = .{};
var nes: nestalgie.Nes.Nes(Frontend) = undefined;

pub const std_options: std.Options = .{ .log_level = .info };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) std.process.fatal("usage: zig build checksum -- <rom.nes> <frame count>", .{});
    const rom_path = args[1];
    const frame_count = std.fmt.parseInt(u32, args[2], 10) catch |err|
        std.process.fatal("invalid frame count '{s}': {t}", .{ args[2], err });
    const rom = std.Io.Dir.cwd().readFileAlloc(init.io, rom_path, arena, max_rom_size) catch |err|
        std.process.fatal("cannot read '{s}': {t}", .{ rom_path, err });

    var frontend: Frontend = .{ .frame_count = frame_count };
    var audio: nestalgie.AudioOutput(Frontend) = .init(&frontend, sample_rate, &frontend.audio_buffer);
    nes.init(&frontend, try nestalgie.Cartridge.load(rom, &cartridge_memory), &audio);
    nes.run();

    const report = try std.fmt.allocPrint(arena, "checksum {x:0>16}, {d} CPU cycles\n", .{ frontend.checksum(), nes.total_cpu_cycles });
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}

test {
    _ = Frontend;
}
