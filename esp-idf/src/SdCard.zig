//! FAT volume of an SD card on the shared SPI bus. `fat_files.zig` handles the files on it.
//! FatFs mounts the first FAT partition of a card with an MBR, or a volume without a partition table. IDF builds FatFs without GPT
//! support, so on a GPT card the disk driver of this file presents the first partition as the whole disk.
//! Every operation mounts the card and unmounts it again. This leaves the SPI bus to the LCD and the touch controller, frees the
//! memory of the file system, and picks up a card inserted later.
const std = @import("std");
const nestalgie = @import("nestalgie");
const fat_files = @import("fat_files.zig");
const idf = @import("idf.zig");
const partition_table = @import("partition_table.zig");
const spi_bus = @import("spi_bus.zig");
const c = idf.c;
const SectorRange = partition_table.SectorRange;

const SdCard = @This();

pub const root_path = fat_files.root_path;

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
    return fat_files.firstFile(allocator);
}

/// Implements `listFolder` of the frontend contract.
pub fn listFolder(path: []const u8, listing: *nestalgie.FolderListing) !void {
    const sd_card: SdCard = try .mount(.read_only);
    defer sd_card.unmount();
    return fat_files.listFolder(path, listing);
}

/// Implements `readFile` of the frontend contract.
pub fn readFile(path: []const u8, allocator: std.mem.Allocator) ![]u8 {
    const sd_card: SdCard = try .mount(.read_only);
    defer sd_card.unmount();
    return fat_files.readFile(path, allocator);
}

/// Implements `writeFile` of the frontend contract. `allocator` holds the paths passed to FatFs.
pub fn writeFile(path: []const u8, contents: []const u8, allocator: std.mem.Allocator) !void {
    const sd_card: SdCard = try .mount(.read_write);
    defer sd_card.unmount();
    return fat_files.writeFile(path, contents, allocator);
}

/// Implements `deleteFile` of the frontend contract. `allocator` holds the paths passed to FatFs.
pub fn deleteFile(path: []const u8, allocator: std.mem.Allocator) !void {
    const sd_card: SdCard = try .mount(.read_write);
    defer sd_card.unmount();
    return fat_files.deleteFile(path, allocator);
}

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

    c.ff_diskio_register(fat_files.drive_number, &disk_driver);
    errdefer c.ff_diskio_register(fat_files.drive_number, null);
    errdefer _ = c.f_mount(null, root_path, 0);
    const mount_now = 1;
    try fat_files.check(c.f_mount(&volume, root_path, mount_now));
    if (access == .read_write) writable_sectors = gpt_partition orelse try mountedMbrPartition();
    return .{ .device = device };
}

/// Returns the whole card if its volume is outside a partition.
fn mountedMbrPartition() !SectorRange {
    if (volume.volbase == 0) return .{ .first = 0, .count = std.math.maxInt(u32) };
    return try partition_table.mbrPartitionAt(Disk{}, volume.volbase) orelse error.NoPartition;
}

/// Only logs a failure, because the result of the operation is still valid. The next mount fails if the card is still in use.
/// Inlining this into its callers would add 1.3 KB of code to internal RAM.
noinline fn unmount(self: SdCard) void {
    fat_files.check(c.f_mount(null, root_path, 0)) catch |err| std.log.err("cannot unmount the SD card: {t}", .{err});
    c.ff_diskio_register(fat_files.drive_number, null);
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
