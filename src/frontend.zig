//! Declarations every frontend type passed to `Nes` must provide.
//!
//! - `palette: [64]Color` maps NES color indices to the frontend's `Color`.
//! - `beginScanline(*Frontend, y: u8) *[256]Color` returns the memory the PPU draws visible scanline `y` into.
//!   The PPU writes all 256 pixels and never reads them back.
//! - `endScanline(*Frontend, y: u8) void` runs once scanline `y` is fully written.
//!   Every scanline of a drawn frame in `visible_scanline_range` gets one `beginScanline` and one `endScanline` in order.
//! - `swapAudioBuffer(*Frontend, filled: []i16) []i16` receives a full audio buffer and returns the
//!   next non-empty buffer to fill. The frontend owns every buffer. The first one is passed to
//!   `AudioOutput.init`. A frontend paces the main loop by blocking here while its audio queue is above its target fill level.
//! - `fetchController1(*Frontend) ?Controller.Status` returns the controller 1 buttons, or null while no controller is
//!   connected. The main loop calls it once per frame, after `pollInput` and before `drawNextFrame`. The buttons that
//!   reach the game stay the same for the whole frame.
//! - `pollInput(*Frontend) LoopControl` runs before each frame of the main loop, `Nes.run` or `MainLoop.run`.
//! - `drawNextFrame(*Frontend) bool` runs before each frame of the main loop, after `pollInput`.
//!   Returning false skips drawing the frame, for example when emulation falls behind the audio clock.
//!   A skipped frame gets no `beginScanline`, `endScanline` or `presentFrame`, but its audio and
//!   everything the game can observe are the same as a drawn frame.
//! - `presentFrame(*Frontend) void` runs after each drawn frame of the main loop.
//!
//! A frontend can declare `pub const visible_scanline_range: ScanlineRange` to hide the scanlines outside it. They cost
//! as little as those of a skipped frame. All scanlines are visible by default.
//!
//! A frontend passed to `MainLoop` also provides four file operations:
//!
//! - `listFolder(*Frontend, path: []const u8, listing: *FolderListing) anyerror!void` calls `listing.addFile` for
//!   every file of a folder and `listing.addFolder` for every subfolder except `.` and `..`, in any order and
//!   without other filtering. It returns `error.FileNotFound` if the folder does not exist.
//! - `readFile(*Frontend, path: []const u8, allocator: Allocator) anyerror![]u8` returns the contents of a file in
//!   memory from `allocator`, which the caller frees.
//! - `writeFile(*Frontend, path: []const u8, contents: []const u8) anyerror!void` creates a file and its missing parent
//!   folders. It writes a temporary file and renames it to `path` once complete, so that an interrupted or failed write
//!   leaves nothing at `path`. It fails if `path` already exists. The name of the temporary file does not end in `.sav`.
//!   It returns `error.SdCardFull` if an SD card has no space left, which the menu reports in its own message.
//! - `deleteFile(*Frontend, path: []const u8) anyerror!void` deletes a file. It keeps every other complete file intact and
//!   returns `error.FileNotFound` if the file does not exist.
//!
//! Such a frontend can also declare `pub fn gameLoaded(*Frontend, path: []const u8) void`. It runs after each game that
//! `MainLoop` loads, from its ROM or from a save. `path` is the path of the ROM and is only valid during the call.
//!
//! `Color` is any type chosen by the frontend. It is inferred from `beginScanline`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Controller = @import("./controller.zig");

pub const LoopControl = enum { keep_running, stop };

/// Whether a frame writes pixels into frontend memory, into a screenshot (see `Nes.captureFrame`) or not at all.
pub const FrameVideo = enum { draw, capture, skip };

/// Scanlines `first` to `last` of the picture, both included.
pub const ScanlineRange = struct {
    first: u8 = 0,
    last: u8 = 239,

    pub fn contains(self: ScanlineRange, y: u8) bool {
        return y >= self.first and y <= self.last;
    }
};

pub fn visibleScanlineRange(comptime Frontend: type) ScanlineRange {
    return if (@hasDecl(Frontend, "visible_scanline_range")) Frontend.visible_scanline_range else .{};
}

/// Names of the files and subfolders of a folder, filled by `Frontend.listFolder`.
/// Every name is its own allocation. `std.heap.ArenaAllocator` updates its memory with atomic instructions, which the
/// ESP32-S3 does not support in PSRAM.
pub const FolderListing = struct {
    allocator: Allocator,
    files: std.ArrayList([]const u8) = .empty,
    folders: std.ArrayList([]const u8) = .empty,

    pub fn init(allocator: Allocator) FolderListing {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *FolderListing) void {
        self.clear();
    }

    pub fn clear(self: *FolderListing) void {
        for ([_]*std.ArrayList([]const u8){ &self.files, &self.folders }) |names| {
            for (names.items) |name| self.allocator.free(name);
            names.clearAndFree(self.allocator);
        }
    }

    /// Copies `name`, which has no folder part.
    pub fn addFile(self: *FolderListing, name: []const u8) Allocator.Error!void {
        try self.addName(&self.files, name);
    }

    /// Copies `name`, which has no parent folder part and no trailing `/`.
    pub fn addFolder(self: *FolderListing, name: []const u8) Allocator.Error!void {
        try self.addName(&self.folders, name);
    }

    /// Removes the files whose name does not match.
    pub fn filterFiles(self: *FolderListing, comptime matches: fn (name: []const u8) bool) void {
        self.filterNames(&self.files, matches);
    }

    /// Removes the subfolders whose name does not match.
    pub fn filterFolders(self: *FolderListing, comptime matches: fn (name: []const u8) bool) void {
        self.filterNames(&self.folders, matches);
    }

    fn filterNames(self: *FolderListing, names: *std.ArrayList([]const u8), comptime matches: fn (name: []const u8) bool) void {
        var kept_count: usize = 0;
        for (names.items) |name| {
            if (matches(name)) {
                names.items[kept_count] = name;
                kept_count += 1;
            } else {
                self.allocator.free(name);
            }
        }
        names.shrinkRetainingCapacity(kept_count);
    }

    fn addName(self: *FolderListing, names: *std.ArrayList([]const u8), name: []const u8) Allocator.Error!void {
        const copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(copy);
        try names.append(self.allocator, copy);
    }
};

pub fn Color(comptime Frontend: type) type {
    if (!@hasDecl(Frontend, "beginScanline")) missing(Frontend, begin_scanline_signature);
    const Scanline = @typeInfo(@TypeOf(Frontend.beginScanline)).@"fn".return_type orelse
        @compileError(@typeName(Frontend) ++ ".beginScanline must return a concrete *[256]Color");
    switch (@typeInfo(Scanline)) {
        .pointer => |pointer| if (pointer.size == .one) switch (@typeInfo(pointer.child)) {
            .array => |array| if (array.len == 256) return array.child,
            else => {},
        },
        else => {},
    }
    @compileError(@typeName(Frontend) ++ ".beginScanline must return *[256]Color, found " ++ @typeName(Scanline));
}

const begin_scanline_signature = "fn beginScanline(*Frontend, y: u8) *[256]Color";

pub fn assertValid(comptime Frontend: type) void {
    const C = Color(Frontend);
    expectFn(Frontend, "beginScanline", fn (*Frontend, u8) *[256]C, begin_scanline_signature);
    expectFn(Frontend, "endScanline", fn (*Frontend, u8) void, "fn endScanline(*Frontend, y: u8) void");
    expectFn(Frontend, "swapAudioBuffer", fn (*Frontend, []i16) []i16, "fn swapAudioBuffer(*Frontend, filled: []i16) []i16");
    expectFn(Frontend, "fetchController1", fn (*Frontend) ?Controller.Status, "fn fetchController1(*Frontend) ?Controller.Status");
    expectFn(Frontend, "pollInput", fn (*Frontend) LoopControl, "fn pollInput(*Frontend) LoopControl");
    expectFn(Frontend, "drawNextFrame", fn (*Frontend) bool, "fn drawNextFrame(*Frontend) bool");
    expectFn(Frontend, "presentFrame", fn (*Frontend) void, "fn presentFrame(*Frontend) void");

    const visible = visibleScanlineRange(Frontend);
    if (visible.first > visible.last or visible.last > 239) {
        @compileError(@typeName(Frontend) ++ ".visible_scanline_range must be a non-empty range within 0 to 239");
    }

    if (!@hasField(Frontend, "palette")) missing(Frontend, "palette: [64]Color");
    if (@FieldType(Frontend, "palette") != [64]C) {
        @compileError(@typeName(Frontend) ++ ".palette must be [64]" ++ @typeName(C) ++
            ", found " ++ @typeName(@FieldType(Frontend, "palette")));
    }
}

/// The core frontend declarations are checked by `assertValid`.
pub fn assertAccessesFiles(comptime Frontend: type) void {
    expectFn(Frontend, "listFolder", fn (*Frontend, []const u8, *FolderListing) anyerror!void, "fn listFolder(*Frontend, path: []const u8, listing: *FolderListing) anyerror!void");
    expectFn(Frontend, "readFile", fn (*Frontend, []const u8, Allocator) anyerror![]u8, "fn readFile(*Frontend, path: []const u8, allocator: Allocator) anyerror![]u8");
    expectFn(Frontend, "writeFile", fn (*Frontend, []const u8, []const u8) anyerror!void, "fn writeFile(*Frontend, path: []const u8, contents: []const u8) anyerror!void");
    expectFn(Frontend, "deleteFile", fn (*Frontend, []const u8) anyerror!void, "fn deleteFile(*Frontend, path: []const u8) anyerror!void");
    if (@hasDecl(Frontend, "gameLoaded")) {
        expectFn(Frontend, "gameLoaded", fn (*Frontend, []const u8) void, "fn gameLoaded(*Frontend, path: []const u8) void");
    }
}

fn expectFn(comptime Frontend: type, comptime name: []const u8, comptime Expected: type, comptime signature: []const u8) void {
    if (!@hasDecl(Frontend, name)) missing(Frontend, signature);
    const Actual = @TypeOf(@field(Frontend, name));
    if (Actual != Expected) {
        @compileError(@typeName(Frontend) ++ "." ++ name ++ " must be `" ++ signature ++ "`, found `" ++ @typeName(Actual) ++ "`");
    }
}

fn missing(comptime Frontend: type, comptime declaration: []const u8) noreturn {
    @compileError(@typeName(Frontend) ++ " is missing `" ++ declaration ++ "`");
}
