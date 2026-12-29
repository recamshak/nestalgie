//! Minimal frontend that proves the core builds without an operating system.
//! The host supplies the `nestalgie_platform_*` functions. `nestalgie_platform_write_audio` blocks
//! until the audio device has room, because it paces `nestalgie_run` and `nestalgie_run_menu`.
const std = @import("std");
const nestalgie = @import("nestalgie");

pub const std_options: std.Options = .{ .logFn = discardLog };

fn discardLog(
    comptime _: std.log.Level,
    comptime _: @EnumLiteral(),
    comptime _: []const u8,
    _: anytype,
) void {}

extern fn nestalgie_platform_poll_controller1() u8;
extern fn nestalgie_platform_write_audio(samples: [*]const i16, sample_count: usize) void;
/// Calls `nestalgie_add_file` for every file and `nestalgie_add_folder` for every subfolder except
/// `.` and `..`, with `listing`.
extern fn nestalgie_platform_list_folder(path: [*]const u8, path_len: usize, listing: *nestalgie.FolderListing) ListResult;
/// Returns a negative number on failure.
extern fn nestalgie_platform_file_size(path: [*]const u8, path_len: usize) i32;
/// Returns false unless it filled `contents`.
extern fn nestalgie_platform_read_file(path: [*]const u8, path_len: usize, contents: [*]u8, contents_len: usize) bool;
/// Follows `writeFile` of the frontend contract. Returns false on failure.
extern fn nestalgie_platform_write_file(path: [*]const u8, path_len: usize, contents: [*]const u8, contents_len: usize) bool;
/// Follows `deleteFile` of the frontend contract.
extern fn nestalgie_platform_delete_file(path: [*]const u8, path_len: usize) DeleteResult;

const ListResult = enum(c_int) { listed, not_found, failed, _ };
const DeleteResult = enum(c_int) { deleted, not_found, failed, _ };

const Frontend = struct {
    palette: [64]u8 = std.simd.iota(u8, 64),
    controller1: nestalgie.Controller.Status = .{},
    audio_buffer: [512]i16 = undefined,
    scanline: [256]u8 = @splat(0),

    pub fn beginScanline(self: *Frontend, _: u8) *[256]u8 {
        return &self.scanline;
    }

    pub fn endScanline(_: *Frontend, _: u8) void {}

    pub fn swapAudioBuffer(self: *Frontend, filled: []i16) []i16 {
        nestalgie_platform_write_audio(filled.ptr, filled.len);
        return &self.audio_buffer;
    }

    pub fn fetchController1(self: *Frontend) ?nestalgie.Controller.Status {
        return self.controller1;
    }

    pub fn pollInput(self: *Frontend) nestalgie.LoopControl {
        self.controller1 = @bitCast(nestalgie_platform_poll_controller1());
        return .keep_running;
    }

    pub fn drawNextFrame(_: *Frontend) bool {
        return true;
    }

    pub fn presentFrame(_: *Frontend) void {}

    pub fn listFolder(_: *Frontend, path: []const u8, listing: *nestalgie.FolderListing) anyerror!void {
        return switch (nestalgie_platform_list_folder(path.ptr, path.len, listing)) {
            .listed => {},
            .not_found => error.FileNotFound,
            .failed, _ => error.UnreadableFolder,
        };
    }

    pub fn readFile(_: *Frontend, path: []const u8, allocator: std.mem.Allocator) anyerror![]u8 {
        const size = std.math.cast(usize, nestalgie_platform_file_size(path.ptr, path.len)) orelse return error.UnreadableFile;
        const contents = try allocator.alloc(u8, size);
        errdefer allocator.free(contents);
        if (!nestalgie_platform_read_file(path.ptr, path.len, contents.ptr, size)) return error.UnreadableFile;
        return contents;
    }

    pub fn writeFile(_: *Frontend, path: []const u8, contents: []const u8) anyerror!void {
        if (!nestalgie_platform_write_file(path.ptr, path.len, contents.ptr, contents.len)) return error.UnwritableFile;
    }

    pub fn deleteFile(_: *Frontend, path: []const u8) anyerror!void {
        return switch (nestalgie_platform_delete_file(path.ptr, path.len)) {
            .deleted => {},
            .not_found => error.FileNotFound,
            .failed, _ => error.UndeletableFile,
        };
    }
};

var frontend: Frontend = .{};
var cartridge_memory: nestalgie.Cartridge.Memory = .{};
var audio: nestalgie.AudioOutput(Frontend) = undefined;
var nes: nestalgie.Nes.Nes(Frontend) = undefined;
var heap: std.heap.FixedBufferAllocator = undefined;
var main_loop: nestalgie.MainLoop(Frontend) = undefined;

export fn nestalgie_load(rom: [*]const u8, rom_len: usize, sample_rate: u32) bool {
    const cartridge = nestalgie.Cartridge.load(rom[0..rom_len], &cartridge_memory) catch return false;
    audio = .init(&frontend, sample_rate, &frontend.audio_buffer);
    nes.init(&frontend, cartridge, &audio);
    return true;
}

export fn nestalgie_run() void {
    nes.run();
}

/// Returns false when `listing` is out of memory.
export fn nestalgie_add_file(listing: *nestalgie.FolderListing, name: [*]const u8, name_len: usize) bool {
    listing.addFile(name[0..name_len]) catch return false;
    return true;
}

/// Returns false when `listing` is out of memory.
export fn nestalgie_add_folder(listing: *nestalgie.FolderListing, name: [*]const u8, name_len: usize) bool {
    listing.addFolder(name[0..name_len]) catch return false;
    return true;
}

/// Runs the menu and the games started from it. `memory` holds the file names, the ROMs and the saves.
/// The fixed buffer does not reuse the memory of a replaced ROM or of a save, so a real frontend needs another allocator.
export fn nestalgie_run_menu(memory: [*]u8, memory_len: usize, sample_rate: u32) void {
    heap = .init(memory[0..memory_len]);
    main_loop.init(&frontend, heap.allocator(), .{ .path = "/games", .name = "Games" }, .init(&frontend, sample_rate, &frontend.audio_buffer));
    main_loop.openMenu();
    main_loop.run();
}
