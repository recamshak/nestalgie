//! Declarations every frontend type passed to `Nes` must provide.
//!
//! - `palette: [64]Color` maps NES color indices to the frontend's `Color`.
//! - `draw(*Frontend, y: u8, scanline: [256]Color) void` receives each visible scanline.
//! - `swapAudioBuffer(*Frontend, filled: []i16) []i16` receives a full audio buffer and returns the
//!   next non-empty buffer to fill. The frontend owns every buffer. The first one is passed to `Nes.init`.
//!   It blocks while the frontend's audio queue is above its target fill level, which makes the audio
//!   device the master clock of `Nes.run`.
//! - `fetchController1(*Frontend) Controller.Status` returns the controller 1 buttons.
//! - `pollInput(*Frontend) LoopControl` runs before each frame of `Nes.run`.
//! - `presentFrame(*Frontend) void` runs after each frame of `Nes.run`.
//!
//! `Color` is any type chosen by the frontend. It is inferred from `draw`.
const std = @import("std");
const Controller = @import("./controller.zig");

pub const LoopControl = enum { keep_running, stop };

pub fn Color(comptime Frontend: type) type {
    if (!@hasDecl(Frontend, "draw")) missing(Frontend, "fn draw(*Frontend, y: u8, scanline: [256]Color) void");
    const params = @typeInfo(@TypeOf(Frontend.draw)).@"fn".params;
    const Scanline = params[params.len - 1].type orelse
        @compileError(@typeName(Frontend) ++ ".draw must take a concrete [256]Color scanline");
    return switch (@typeInfo(Scanline)) {
        .array => |array| array.child,
        else => @compileError(@typeName(Frontend) ++ ".draw scanline must be [256]Color, found " ++ @typeName(Scanline)),
    };
}

pub fn assertValid(comptime Frontend: type) void {
    const C = Color(Frontend);
    expectFn(Frontend, "draw", fn (*Frontend, u8, [256]C) void, "fn draw(*Frontend, y: u8, scanline: [256]Color) void");
    expectFn(Frontend, "swapAudioBuffer", fn (*Frontend, []i16) []i16, "fn swapAudioBuffer(*Frontend, filled: []i16) []i16");
    expectFn(Frontend, "fetchController1", fn (*Frontend) Controller.Status, "fn fetchController1(*Frontend) Controller.Status");
    expectFn(Frontend, "pollInput", fn (*Frontend) LoopControl, "fn pollInput(*Frontend) LoopControl");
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
