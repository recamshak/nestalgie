//! Access to the NVS partition, which keeps values in flash across power cycles.
//! A write stalls the emulator, because code in flash and data in PSRAM are unavailable while the flash is written.
//! NVS does not write a value that is already stored.
const std = @import("std");
const idf = @import("idf.zig");
const c = idf.c;

const namespace = "nestalgie";

/// Must run before `open`. Erases a partition that is unusable, for example because another firmware filled it.
pub fn init() idf.Error!void {
    idf.check(c.nvs_flash_init()) catch |err| switch (err) {
        error.NvsNoFreePages, error.NvsNewVersionFound => {
            std.log.warn("erasing the NVS partition: {t}", .{err});
            try idf.check(c.nvs_flash_erase());
            try idf.check(c.nvs_flash_init());
        },
        else => return err,
    };
}

/// The caller closes the handle with `nvs_close`. Returns `error.NvsNotFound` for reading before the first write.
pub fn open(mode: c.nvs_open_mode_t) idf.Error!c.nvs_handle_t {
    var handle: c.nvs_handle_t = 0;
    try idf.check(c.nvs_open(namespace, mode, &handle));
    return handle;
}
