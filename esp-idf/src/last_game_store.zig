//! Keeps the path of the last loaded game in the NVS partition across power cycles.
const std = @import("std");
const idf = @import("idf.zig");
const nvs = @import("nvs.zig");
const c = idf.c;

const key = "last_game";

/// Returns null when no path is stored. The caller frees the path.
pub fn load(allocator: std.mem.Allocator) !?[]u8 {
    return readPath(allocator) catch |err| switch (err) {
        error.NvsNotFound => null,
        else => err,
    };
}

pub fn save(path: []const u8) idf.Error!void {
    const handle = try nvs.open(c.NVS_READWRITE);
    defer c.nvs_close(handle);
    try idf.check(c.nvs_set_blob(handle, key, path.ptr, path.len));
    try idf.check(c.nvs_commit(handle));
}

fn readPath(allocator: std.mem.Allocator) ![]u8 {
    const handle = try nvs.open(c.NVS_READONLY);
    defer c.nvs_close(handle);
    var length: usize = 0;
    try idf.check(c.nvs_get_blob(handle, key, null, &length));
    const path = try allocator.alloc(u8, length);
    errdefer allocator.free(path);
    try idf.check(c.nvs_get_blob(handle, key, path.ptr, &length));
    return path;
}
