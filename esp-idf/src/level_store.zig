//! Keeps the levels in the NVS partition across power cycles.
const std = @import("std");
const idf = @import("idf.zig");
const Levels = @import("levels.zig").Levels;
const c = idf.c;

const namespace = "nestalgie";
const key = "levels";

/// Returns the default levels when none are stored. Must run before `save`. Erases an NVS partition that is unusable,
/// for example because another firmware filled it.
pub fn load() idf.Error!Levels {
    try initPartition();
    return readLevels() catch |err| switch (err) {
        error.NvsNotFound => .{},
        else => err,
    };
}

/// Stalls the emulator, because code in flash and data in PSRAM are unavailable while the flash is written.
pub fn save(levels: Levels) idf.Error!void {
    const handle = try open(c.NVS_READWRITE);
    defer c.nvs_close(handle);
    try idf.check(c.nvs_set_u16(handle, key, levels.encode()));
    try idf.check(c.nvs_commit(handle));
}

fn readLevels() idf.Error!Levels {
    const handle = try open(c.NVS_READONLY);
    defer c.nvs_close(handle);
    var encoded: u16 = undefined;
    try idf.check(c.nvs_get_u16(handle, key, &encoded));
    return Levels.decode(encoded) orelse {
        std.log.warn("ignoring the invalid stored levels 0x{x}", .{encoded});
        return .{};
    };
}

fn open(mode: c.nvs_open_mode_t) idf.Error!c.nvs_handle_t {
    var handle: c.nvs_handle_t = 0;
    try idf.check(c.nvs_open(namespace, mode, &handle));
    return handle;
}

fn initPartition() idf.Error!void {
    idf.check(c.nvs_flash_init()) catch |err| switch (err) {
        error.NvsNoFreePages, error.NvsNewVersionFound => {
            std.log.warn("erasing the NVS partition: {t}", .{err});
            try idf.check(c.nvs_flash_erase());
            try idf.check(c.nvs_flash_init());
        },
        else => return err,
    };
}
