//! Read-only FAT volume of an SD card on the shared SPI bus.
//! FatFs mounts the first FAT partition of a card with an MBR, or a volume without a partition table. IDF builds FatFs without GPT
//! support, so on a GPT card the disk driver of this file presents the first partition as the whole disk.
//! Every operation mounts the card and unmounts it again. This leaves the SPI bus to the LCD and the touch controller, frees the
//! memory of the file system, and picks up a card inserted later.
const std = @import("std");
const nestalgie = @import("nestalgie");
const gpt = @import("gpt.zig");
const idf = @import("idf.zig");
const spi_bus = @import("spi_bus.zig");
const c = idf.c;

const SdCard = @This();

const drive_number = 0;
const drive_path = std.fmt.comptimePrint("{d}:", .{drive_number});

/// Paths are UTF-8 with `CONFIG_FATFS_API_ENCODING_UTF_8`.
pub const root_path = drive_path;

const FatError = error{ NoFatVolume, FileNotFound, FatFsFailure };

device: c.sdspi_dev_handle_t,

/// The FatFs disk driver callbacks receive no context pointer.
var card: idf.SdmmcCard = undefined;
var first_sector: u32 = 0;
var volume: c.FATFS = .{};

/// A card starts in SD mode, in which it can respond to the traffic of other devices, and leaves it when it is first mounted.
/// This must run after `spi_bus.init` and before any other device uses the bus.
pub fn enterSpiMode() !void {
    const sd_card: SdCard = try .mount();
    sd_card.unmount();
}

/// Returns the path of the first file of the root folder, in directory order. The caller frees it.
pub fn firstFile(allocator: std.mem.Allocator) ![]u8 {
    const sd_card: SdCard = try .mount();
    defer sd_card.unmount();
    var folder: Folder = undefined;
    try folder.open(root_path);
    defer folder.close();
    while (try folder.next()) |entry| {
        if (!entry.is_folder) return std.mem.concat(allocator, u8, &.{ root_path, "/", entry.name });
    }
    return error.NoFile;
}

/// Implements `listFolder` of the frontend contract.
pub fn listFolder(path: []const u8, listing: *nestalgie.FolderListing) !void {
    const path_z = try listing.allocator.dupeSentinel(u8, path, 0);
    defer listing.allocator.free(path_z);
    const sd_card: SdCard = try .mount();
    defer sd_card.unmount();
    var folder: Folder = undefined;
    try folder.open(path_z);
    defer folder.close();
    while (try folder.next()) |entry| {
        if (entry.is_folder) try listing.addFolder(entry.name) else try listing.addFile(entry.name);
    }
}

/// Implements `readFile` of the frontend contract.
pub fn readFile(path: []const u8, allocator: std.mem.Allocator) ![]u8 {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const sd_card: SdCard = try .mount();
    defer sd_card.unmount();

    // `f_open` allocates the sector buffer only when `buf` is null.
    var file: c.FIL = .{};
    try checkFat(c.f_open(&file, path_z, c.FA_READ));
    defer _ = c.f_close(&file);
    const contents = try allocator.alloc(u8, file.obj.objsize);
    errdefer allocator.free(contents);
    std.log.info("reading {s} from the SD card, {d} bytes", .{ path, contents.len });
    var bytes_read: c.UINT = 0;
    try checkFat(c.f_read(&file, contents.ptr, contents.len, &bytes_read));
    if (bytes_read != contents.len) return error.TruncatedFile;
    return contents;
}

/// Must not move while open, because the names point into it.
const Folder = struct {
    const Entry = struct {
        /// Valid until the next call of `next`.
        name: []const u8,
        is_folder: bool,
    };

    directory: c.FF_DIR,
    info: c.FILINFO,

    fn open(self: *Folder, path: [*:0]const u8) FatError!void {
        try checkFat(c.f_opendir(&self.directory, path));
    }

    fn close(self: *Folder) void {
        _ = c.f_closedir(&self.directory);
    }

    /// Never returns `.` and `..`, which FatFs leaves out.
    fn next(self: *Folder) FatError!?Entry {
        try checkFat(c.f_readdir(&self.directory, &self.info));
        const name = std.mem.sliceTo(&self.info.fname, 0);
        if (name.len == 0) return null;
        return .{ .name = @ptrCast(name), .is_folder = self.info.fattrib & c.AM_DIR != 0 };
    }
};

fn mount() !SdCard {
    const device_config: c.sdspi_device_config_t = .{
        .host_id = spi_bus.host,
        .gpio_cs = c.CONFIG_NESTALGIE_SD_PIN_CS,
        .gpio_cd = c.GPIO_NUM_NC,
        .gpio_wp = c.GPIO_NUM_NC,
        .gpio_int = c.GPIO_NUM_NC,
    };
    try idf.check(c.sdspi_host_init());
    var device: c.sdspi_dev_handle_t = undefined;
    try idf.check(c.sdspi_host_init_device(&device_config, &device));
    errdefer removeDevice(device) catch {};

    const host = hostFor(device);
    try idf.check(c.sdmmc_card_init(&host, @ptrCast(&card)));
    first_sector = try gpt.firstPartitionStart(Disk{}) orelse 0;

    c.ff_diskio_register(drive_number, &disk_driver);
    errdefer c.ff_diskio_register(drive_number, null);
    errdefer _ = c.f_mount(null, drive_path, 0);
    const mount_now = 1;
    try checkFat(c.f_mount(&volume, drive_path, mount_now));
    return .{ .device = device };
}

/// Only logs a failure, because the result of the operation is still valid. The next mount fails if the card is still in use.
fn unmount(self: SdCard) void {
    checkFat(c.f_mount(null, drive_path, 0)) catch |err| std.log.err("cannot unmount the SD card: {t}", .{err});
    c.ff_diskio_register(drive_number, null);
    removeDevice(self.device) catch |err| std.log.err("cannot release the SD card: {t}", .{err});
}

fn removeDevice(device: c.sdspi_dev_handle_t) idf.Error!void {
    try idf.check(c.sdspi_host_remove_device(device));
    // The SDSPI driver leaves the line floating, and a selected card would react to the LCD traffic.
    try spi_bus.deselect(c.CONFIG_NESTALGIE_SD_PIN_CS);
}

/// Mirrors `SDSPI_HOST_DEFAULT`, which translate-c cannot translate.
fn hostFor(device: c.sdspi_dev_handle_t) c.sdmmc_host_t {
    return .{
        .flags = c.SDMMC_HOST_FLAG_SPI | c.SDMMC_HOST_FLAG_DEINIT_ARG,
        .slot = device,
        .max_freq_khz = c.SDMMC_FREQ_DEFAULT,
        .io_voltage = 3.3,
        .driver_strength = c.SDMMC_DRIVER_STRENGTH_B,
        .current_limit = c.SDMMC_CURRENT_LIMIT_200MA,
        .init = c.sdspi_host_init,
        .set_card_clk = c.sdspi_host_set_card_clk,
        .do_transaction = c.sdspi_host_do_transaction,
        .unnamed_0 = .{ .deinit_p = c.sdspi_host_remove_device },
        .io_int_enable = c.sdspi_host_io_int_enable,
        .io_int_wait = c.sdspi_host_io_int_wait,
        .get_real_freq = c.sdspi_host_get_real_freq,
        .input_delay_phase = c.SDMMC_DELAY_PHASE_0,
        .unaligned_multi_block_rw_max_chunk_size = 16,
        .check_buffer_alignment = c.sdspi_host_check_buffer_alignment,
    };
}

fn checkFat(result: c.FRESULT) FatError!void {
    switch (result) {
        c.FR_OK => {},
        c.FR_NO_FILESYSTEM => return error.NoFatVolume,
        c.FR_NO_FILE, c.FR_NO_PATH => return error.FileNotFound,
        else => {
            std.log.err("FatFs error {d}", .{result});
            return error.FatFsFailure;
        },
    }
}

const Disk = struct {
    pub fn readSector(_: Disk, index: u32, sector: *gpt.Sector) idf.Error!void {
        try idf.check(c.sdmmc_read_sectors(@ptrCast(&card), sector, index, 1));
    }
};

comptime {
    // FatFs asks the driver for the sector size only when it is built for several sizes.
    std.debug.assert(c.CONFIG_WL_SECTOR_SIZE == @sizeOf(gpt.Sector));
}

/// `STA_PROTECT` makes FatFs refuse to write, so it never calls the missing `write` and `ioctl` callbacks.
const disk_driver: c.ff_diskio_impl_t = .{
    .init = diskStatus,
    .status = diskStatus,
    .read = readDisk,
};

fn diskStatus(_: u8) callconv(.c) c.DSTATUS {
    return c.STA_PROTECT;
}

fn readDisk(_: u8, buffer: [*c]u8, sector: u32, count: c_uint) callconv(.c) c.DRESULT {
    idf.check(c.sdmmc_read_sectors(@ptrCast(&card), buffer, first_sector + sector, count)) catch |err| {
        std.log.err("cannot read {d} sectors at {d}: {t}", .{ count, sector, err });
        return c.RES_ERROR;
    };
    return c.RES_OK;
}
