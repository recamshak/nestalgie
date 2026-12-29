//! FAT volume of an SD card on the shared SPI bus.
//! FatFs mounts the first FAT partition of a card with an MBR, or a volume without a partition table. IDF builds FatFs without GPT
//! support, so on a GPT card the disk driver of this file presents the first partition as the whole disk.
//! Every operation mounts the card and unmounts it again. This leaves the SPI bus to the LCD and the touch controller, frees the
//! memory of the file system, and picks up a card inserted later.
const std = @import("std");
const nestalgie = @import("nestalgie");
const idf = @import("idf.zig");
const partition_table = @import("partition_table.zig");
const spi_bus = @import("spi_bus.zig");
const c = idf.c;
const SectorRange = partition_table.SectorRange;

const SdCard = @This();

const drive_number = 0;
const drive_path = std.fmt.comptimePrint("{d}:", .{drive_number});

/// Paths are UTF-8 with `CONFIG_FATFS_API_ENCODING_UTF_8`.
pub const root_path = drive_path;

const temporary_file_suffix = ".tmp";

const FatError = error{ NoFatVolume, FileNotFound, PathAlreadyExists, SdCardFull, FatFsFailure };

const Access = enum { read_only, read_write };

device: c.sdspi_dev_handle_t,

/// The FatFs disk driver callbacks receive no context pointer.
var card: idf.SdmmcCard = undefined;
var first_sector: u32 = 0;
/// Null while the card is mounted for reading.
var writable_sectors: ?SectorRange = null;
var transaction_failed = false;
var volume: c.FATFS = .{};

/// A card starts in SD mode, in which it can respond to the traffic of other devices, and leaves it when it is first mounted.
/// This must run after `spi_bus.init` and before any other device uses the bus.
pub fn enterSpiMode() !void {
    const sd_card: SdCard = try .mount(.read_only);
    sd_card.unmount();
}

/// Returns the path of the first file of the root folder, in directory order. The caller frees it.
pub fn firstFile(allocator: std.mem.Allocator) ![]u8 {
    const sd_card: SdCard = try .mount(.read_only);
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
    const sd_card: SdCard = try .mount(.read_only);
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
    const sd_card: SdCard = try .mount(.read_only);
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

/// Implements `writeFile` of the frontend contract. `allocator` holds the paths passed to FatFs.
pub fn writeFile(path: []const u8, contents: []const u8, allocator: std.mem.Allocator) !void {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const temporary_path = try temporaryPath(path, allocator);
    defer allocator.free(temporary_path);
    const sd_card: SdCard = try .mount(.read_write);
    defer sd_card.unmount();

    try createParentFolders(path_z);
    writeNewFile(temporary_path, contents) catch |err| {
        _ = c.f_unlink(temporary_path);
        return err;
    };
    checkFat(c.f_rename(temporary_path, path_z)) catch |err| {
        // After a disk error, `path` can already refer to the clusters of the temporary file, which `f_unlink` would free.
        if (err != error.FatFsFailure) _ = c.f_unlink(temporary_path);
        return err;
    };
}

/// Implements `deleteFile` of the frontend contract. `allocator` holds the paths passed to FatFs.
pub fn deleteFile(path: []const u8, allocator: std.mem.Allocator) !void {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const temporary_path = try temporaryPath(path, allocator);
    defer allocator.free(temporary_path);
    const sd_card: SdCard = try .mount(.read_write);
    defer sd_card.unmount();

    try deleteLeftoverOfRename(temporary_path, try firstCluster(path_z));
    const result = c.f_unlink(path_z);
    // `checkFat` maps `FR_DENIED` to a full card.
    if (result == c.FR_DENIED) return error.ReadOnlyFile;
    try checkFat(result);
}

/// An interrupted `f_rename` leaves the temporary file on the clusters of the renamed file. `f_unlink` of either one frees them,
/// and the next `writeFile` would free them again through the other one, after another file could have received them.
fn deleteLeftoverOfRename(temporary_path: [*:0]const u8, renamed_file_cluster: u32) FatError!void {
    const temporary_file_cluster = firstCluster(temporary_path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (temporary_file_cluster != renamed_file_cluster) return;
    try detachClusters(temporary_path);
    try checkFat(c.f_unlink(temporary_path));
}

/// Leaves an empty file at `path` without freeing its clusters.
fn detachClusters(path: [*:0]const u8) FatError!void {
    var file: c.FIL = .{};
    try checkFat(c.f_open(&file, path, c.FA_WRITE));
    file.obj.sclust = 0;
    file.obj.objsize = 0;
    // `f_close` only updates the directory entry of a file that was written to, even if the write is empty.
    var bytes_written: c.UINT = 0;
    const write_result = c.f_write(&file, "", 0, &bytes_written);
    const close_result = c.f_close(&file);
    try checkFat(write_result);
    try checkFat(close_result);
}

/// Returns 0 for a file without clusters.
fn firstCluster(path: [*:0]const u8) FatError!u32 {
    var file: c.FIL = .{};
    try checkFat(c.f_open(&file, path, c.FA_READ));
    defer _ = c.f_close(&file);
    return file.obj.sclust;
}

/// The caller frees the result.
fn temporaryPath(path: []const u8, allocator: std.mem.Allocator) ![:0]u8 {
    return std.mem.concatWithSentinel(allocator, u8, &.{ path, temporary_file_suffix }, 0);
}

/// `path` is unchanged on return.
fn createParentFolders(path: [:0]u8) FatError!void {
    var search_start = root_path.len + 1;
    while (std.mem.findScalarPos(u8, path, search_start, '/')) |separator| : (search_start = separator + 1) {
        path[separator] = 0;
        defer path[separator] = '/';
        checkFat(c.f_mkdir(path)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
}

/// Replaces the file an interrupted write left at `path`.
fn writeNewFile(path: [*:0]const u8, contents: []const u8) FatError!void {
    var file: c.FIL = .{};
    try checkFat(c.f_open(&file, path, c.FA_WRITE | c.FA_CREATE_ALWAYS));
    var bytes_written: c.UINT = 0;
    const write_result = c.f_write(&file, contents.ptr, contents.len, &bytes_written);
    const close_result = c.f_close(&file);
    try checkFat(write_result);
    // FatFs reports a full volume only through the number of bytes.
    if (bytes_written != contents.len) return error.SdCardFull;
    try checkFat(close_result);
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

fn mount(access: Access) !SdCard {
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
    const gpt_partition = try partition_table.firstGptPartition(Disk{});
    first_sector = if (gpt_partition) |partition| partition.first else 0;
    writable_sectors = null;

    c.ff_diskio_register(drive_number, &disk_driver);
    errdefer c.ff_diskio_register(drive_number, null);
    errdefer _ = c.f_mount(null, drive_path, 0);
    const mount_now = 1;
    try checkFat(c.f_mount(&volume, drive_path, mount_now));
    if (access == .read_write) writable_sectors = gpt_partition orelse try mountedMbrPartition();
    return .{ .device = device };
}

/// Returns the whole card if its volume is outside a partition.
fn mountedMbrPartition() !SectorRange {
    if (volume.volbase == 0) return .{ .first = 0, .count = std.math.maxInt(u32) };
    return try partition_table.mbrPartitionAt(Disk{}, volume.volbase) orelse error.NoPartition;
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
        .do_transaction = doTransaction,
        .unnamed_0 = .{ .deinit_p = c.sdspi_host_remove_device },
        .io_int_enable = c.sdspi_host_io_int_enable,
        .io_int_wait = c.sdspi_host_io_int_wait,
        .get_real_freq = c.sdspi_host_get_real_freq,
        .input_delay_phase = c.SDMMC_DELAY_PHASE_0,
        .unaligned_multi_block_rw_max_chunk_size = 16,
        .check_buffer_alignment = c.sdspi_host_check_buffer_alignment,
    };
}

fn doTransaction(slot: c_int, command: [*c]c.sdmmc_command_t) callconv(.c) c.esp_err_t {
    const result = c.sdspi_host_do_transaction(slot, command);
    if (result != c.ESP_OK) transaction_failed = true;
    return result;
}

fn checkFat(result: c.FRESULT) FatError!void {
    switch (result) {
        c.FR_OK => {},
        c.FR_NO_FILESYSTEM => return error.NoFatVolume,
        c.FR_NO_FILE, c.FR_NO_PATH => return error.FileNotFound,
        c.FR_EXIST => return error.PathAlreadyExists,
        // The result of `f_open`, `f_mkdir` and `f_rename` when no cluster is free for a folder.
        c.FR_DENIED => return error.SdCardFull,
        else => {
            std.log.err("FatFs error {d}", .{result});
            return error.FatFsFailure;
        },
    }
}

const Disk = struct {
    pub fn readSector(_: Disk, index: u32, sector: *partition_table.Sector) idf.Error!void {
        try idf.check(c.sdmmc_read_sectors(@ptrCast(&card), sector, index, 1));
    }
};

comptime {
    // FatFs asks the driver for the sector size only when it is built for several sizes.
    std.debug.assert(c.CONFIG_WL_SECTOR_SIZE == @sizeOf(partition_table.Sector));
}

const disk_driver: c.ff_diskio_impl_t = .{
    .init = diskStatus,
    .status = diskStatus,
    .read = readDisk,
    .write = writeDisk,
    .ioctl = controlDisk,
};

fn diskStatus(_: u8) callconv(.c) c.DSTATUS {
    return if (writable_sectors == null) c.STA_PROTECT else 0;
}

fn readDisk(_: u8, buffer: [*c]u8, sector: u32, count: c_uint) callconv(.c) c.DRESULT {
    idf.check(c.sdmmc_read_sectors(@ptrCast(&card), buffer, first_sector + sector, count)) catch |err| {
        std.log.err("cannot read {d} sectors at {d}: {t}", .{ count, sector, err });
        return c.RES_ERROR;
    };
    return c.RES_OK;
}

fn writeDisk(_: u8, buffer: [*c]const u8, sector: u32, count: c_uint) callconv(.c) c.DRESULT {
    writeSectors(buffer, .{ .first = first_sector +| sector, .count = count }) catch |err| {
        std.log.err("cannot write {d} sectors at {d}: {t}", .{ count, sector, err });
        return c.RES_ERROR;
    };
    return c.RES_OK;
}

fn writeSectors(buffer: [*c]const u8, sectors: SectorRange) !void {
    const writable = writable_sectors orelse return error.WriteProtected;
    if (!writable.contains(sectors)) return error.OutsidePartition;
    transaction_failed = false;
    try idf.check(c.sdmmc_write_sectors(@ptrCast(&card), buffer, sectors.first, sectors.count));
    // `sdmmc_write_sectors` returns `ESP_OK` for a failed write of several sectors if the card then reports how many it wrote.
    if (transaction_failed) return error.IncompleteWrite;
}

fn controlDisk(_: u8, command: u8, _: ?*anyopaque) callconv(.c) c.DRESULT {
    return switch (command) {
        // `sdmmc_write_sectors` returns once the card has stored the sectors.
        c.CTRL_SYNC => c.RES_OK,
        else => c.RES_PARERR,
    };
}
