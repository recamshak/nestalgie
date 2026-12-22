//! Declarations every frontend type passed to `Nes` must provide.
//!
//! - `palette: [64]Color` maps NES color indices to the frontend's `Color`.
//! - `beginScanline(*Frontend, y: u8) *[256]Color` returns the memory the PPU draws visible scanline `y` into.
//!   The PPU writes all 256 pixels and never reads them back.
//! - `endScanline(*Frontend, y: u8) void` runs once scanline `y` is fully written.
//!   Every visible scanline of a drawn frame, 0 to 239, gets one `beginScanline` and one `endScanline` in order.
//! - `swapAudioBuffer(*Frontend, filled: []i16) []i16` receives a full audio buffer and returns the
//!   next non-empty buffer to fill. The frontend owns every buffer. The first one is passed to `Nes.init`.
//!   A frontend paces `Nes.run` by blocking here while its audio queue is above its target fill level.
//! - `fetchController1(*Frontend) Controller.Status` returns the controller 1 buttons.
//! - `pollInput(*Frontend) LoopControl` runs before each frame of `Nes.run`.
//! - `drawNextFrame(*Frontend) bool` runs before each frame of `Nes.run`, after `pollInput`.
//!   Returning false skips drawing the frame, for example while an LCD transfer is still busy or when
//!   emulation falls behind the audio clock. A skipped frame gets no `beginScanline`, `endScanline` or
//!   `presentFrame`, but its audio and everything the game can observe are the same as a drawn frame.
//! - `presentFrame(*Frontend) void` runs after each drawn frame of `Nes.run`.
//!
//! `Color` is any type chosen by the frontend. It is inferred from `beginScanline`.
const std = @import("std");
const Controller = @import("./controller.zig");

pub const LoopControl = enum { keep_running, stop };

/// Whether a frame writes pixels into frontend memory.
pub const FrameVideo = enum { draw, skip };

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
    expectFn(Frontend, "fetchController1", fn (*Frontend) Controller.Status, "fn fetchController1(*Frontend) Controller.Status");
    expectFn(Frontend, "pollInput", fn (*Frontend) LoopControl, "fn pollInput(*Frontend) LoopControl");
    expectFn(Frontend, "drawNextFrame", fn (*Frontend) bool, "fn drawNextFrame(*Frontend) bool");
    expectFn(Frontend, "presentFrame", fn (*Frontend) void, "fn presentFrame(*Frontend) void");

    if (!@hasField(Frontend, "palette")) missing(Frontend, "palette: [64]Color");
    if (@FieldType(Frontend, "palette") != [64]C) {
        @compileError(@typeName(Frontend) ++ ".palette must be [64]" ++ @typeName(C) ++
            ", found " ++ @typeName(@FieldType(Frontend, "palette")));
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
