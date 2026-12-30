//! Keeps the levels in the NVS partition across power cycles.
const std = @import("std");
const idf = @import("idf.zig");
const Levels = @import("levels.zig").Levels;
const nvs = @import("nvs.zig");
const c = idf.c;

const key = "levels";

/// Returns the default levels when none are stored.
pub fn load() idf.Error!Levels {
    return readLevels() catch |err| switch (err) {
        error.NvsNotFound => .{},
        else => err,
    };
}

pub fn save(levels: Levels) idf.Error!void {
    const handle = try nvs.open(c.NVS_READWRITE);
    defer c.nvs_close(handle);
    try idf.check(c.nvs_set_u16(handle, key, levels.encode()));
    try idf.check(c.nvs_commit(handle));
}

fn readLevels() idf.Error!Levels {
    const handle = try nvs.open(c.NVS_READONLY);
    defer c.nvs_close(handle);
    var encoded: u16 = undefined;
    try idf.check(c.nvs_get_u16(handle, key, &encoded));
    return Levels.decode(encoded) orelse {
        std.log.warn("ignoring the invalid stored levels 0x{x}", .{encoded});
        return .{};
    };
}
