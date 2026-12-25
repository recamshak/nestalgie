//! Allocates from PSRAM, for data too large for internal RAM.
//! The memory must not hold atomics that are updated in one step, because the ESP32-S3 cannot do so in PSRAM.
const std = @import("std");
const idf = @import("idf.zig");
const c = idf.c;

pub const allocator: std.mem.Allocator = .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = alloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = free,
    },
};

fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    return @ptrCast(c.heap_caps_aligned_alloc(alignment.toByteUnits(), len, c.MALLOC_CAP_SPIRAM));
}

fn free(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    c.heap_caps_free(memory.ptr);
}
