//! FAT volume of an SD card on the shared SPI bus. `fat_volume.zig` mounts it, and `fat_files.zig` handles the files on it.
//! The card stays initialized between operations, because a card needs about 300 ms to start after the reset that begins its
//! initialization. The volume is only mounted during an operation, so that its data is never older than the card.
const std = @import("std");
const nestalgie = @import("nestalgie");
const fat_files = @import("fat_files.zig");
const fat_volume = @import("fat_volume.zig");
const idf = @import("idf.zig");
const spi_bus = @import("spi_bus.zig");
const c = idf.c;
const Sector = @import("partition_table.zig").Sector;

pub const root_path = fat_files.root_path;

/// Null while no card is initialized.
var initialized_device: ?c.sdspi_dev_handle_t = null;
/// `fat_volume.Disk` passes no context pointer.
var card: idf.SdmmcCard = undefined;
var transaction_failed = false;
var write_failed = false;

/// A card starts in SD mode, in which it can respond to the traffic of other devices, and leaves it when it is first initialized.
/// This must run after `spi_bus.init` and before any other device uses the bus.
pub fn enterSpiMode() !void {
    try mount(.read_only);
    unmount();
}

/// Returns the path of the first file of the root folder, in directory order. The caller frees it.
pub fn firstFile(allocator: std.mem.Allocator) ![]u8 {
    try mount(.read_only);
    defer unmount();
    return fat_files.firstFile(allocator);
}

/// Implements `listFolder` of the frontend contract.
pub fn listFolder(path: []const u8, listing: *nestalgie.FolderListing) !void {
    try mount(.read_only);
    defer unmount();
    return fat_files.listFolder(path, listing);
}

/// Implements `readFile` of the frontend contract.
pub fn readFile(path: []const u8, allocator: std.mem.Allocator) ![]u8 {
    try mount(.read_only);
    defer unmount();
    return fat_files.readFile(path, allocator);
}

/// Implements `writeFile` of the frontend contract. `allocator` holds the paths passed to FatFs.
pub fn writeFile(path: []const u8, contents: []const u8, allocator: std.mem.Allocator) !void {
    try mount(.read_write);
    defer unmount();
    return fat_files.writeFile(path, contents, allocator);
}

/// Implements `deleteFile` of the frontend contract. `allocator` holds the paths passed to FatFs.
pub fn deleteFile(path: []const u8, allocator: std.mem.Allocator) !void {
    try mount(.read_write);
    defer unmount();
    return fat_files.deleteFile(path, allocator);
}

fn mount(access: fat_volume.Access) !void {
    if (initialized_device) |device| {
        // A card inserted since the last operation rejects the reads of the mount until it is initialized.
        if (mountOnInitializedCard(access)) return else |err| std.log.warn("initializing the SD card again: {t}", .{err});
        initialized_device = null;
        try removeDevice(device);
    }
    const device = try initCard();
    errdefer removeDevice(device) catch {};
    try fat_volume.mount(disk, access);
    initialized_device = device;
    write_failed = false;
}

/// A mount only reads, so it cannot tell whether a card recovered from a failed write.
fn mountOnInitializedCard(access: fat_volume.Access) !void {
    if (write_failed) return error.EarlierWriteFailed;
    try fat_volume.mount(disk, access);
}

/// Only logs a failure, because the result of the operation is still valid.
/// Inlining this into its callers would add 1.3 KB of code to internal RAM.
noinline fn unmount() void {
    fat_volume.unmount() catch |err| std.log.err("cannot unmount the volume of the SD card: {t}", .{err});
}

fn initCard() idf.Error!c.sdspi_dev_handle_t {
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
    return device;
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

const disk: fat_volume.Disk = .{ .readSectors = readSectors, .writeSectors = writeSectors };

fn readSectors(first: u32, sectors: []Sector) !void {
    try idf.check(c.sdmmc_read_sectors(@ptrCast(&card), sectors.ptr, first, sectors.len));
}

fn writeSectors(first: u32, sectors: []const Sector) !void {
    errdefer write_failed = true;
    transaction_failed = false;
    try idf.check(c.sdmmc_write_sectors(@ptrCast(&card), sectors.ptr, first, sectors.len));
    // `sdmmc_write_sectors` returns `ESP_OK` for a failed write of several sectors if the card then reports how many it wrote.
    if (transaction_failed) return error.IncompleteWrite;
}
