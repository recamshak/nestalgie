//! Read-only FAT volume of an SD card on the shared SPI bus.
//! FatFs mounts the first FAT partition of a card with an MBR, or a volume without a partition table. IDF builds FatFs without GPT
//! support, so on a GPT card the disk driver of this file presents the first partition as the whole disk.
const std = @import("std");
const gpt = @import("gpt.zig");
const idf = @import("idf.zig");
const spi_bus = @import("spi_bus.zig");
const c = idf.c;

const SdCard = @This();

const drive_number = 0;
const drive_path = std.fmt.comptimePrint("{d}:", .{drive_number});

const FatError = error{ NoFatVolume, FatFsFailure };

device: c.sdspi_dev_handle_t,

/// The FatFs disk driver callbacks receive no context pointer.
var card: idf.SdmmcCard = undefined;
var first_sector: u32 = 0;
var volume: c.FATFS = .{};

/// `spi_bus.init` must run first.
pub fn mount() !SdCard {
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

pub fn unmount(self: SdCard) !void {
    try checkFat(c.f_mount(null, drive_path, 0));
    c.ff_diskio_register(drive_number, null);
    try removeDevice(self.device);
}

fn removeDevice(device: c.sdspi_dev_handle_t) idf.Error!void {
    try idf.check(c.sdspi_host_remove_device(device));
    // The SDSPI driver leaves the line floating, and a selected card would react to the LCD traffic.
    try spi_bus.deselect(c.CONFIG_NESTALGIE_SD_PIN_CS);
}

/// Reads the first file of the root directory, in directory order, into PSRAM. The caller owns the memory and
/// frees it with `heap_caps_free`.
pub fn readFirstFile(_: SdCard) ![]u8 {
    var directory: c.FF_DIR = undefined;
    try checkFat(c.f_opendir(&directory, drive_path));
    defer _ = c.f_closedir(&directory);

    var entry: c.FILINFO = undefined;
    while (true) {
        try checkFat(c.f_readdir(&directory, &entry));
        if (entry.fname[0] == 0) return error.NoFile;
        if (entry.fattrib & c.AM_DIR == 0) return readFile(@ptrCast(&entry.fname), entry.fsize);
    }
}

fn readFile(name: [*:0]const u8, size: usize) ![]u8 {
    if (size == 0) return error.EmptyFile;
    std.log.info("reading {s} from the SD card, {d} bytes", .{ name, size });
    // `f_open` allocates the sector buffer only when `buf` is null.
    var file: c.FIL = .{};
    // The first volume is the default drive, so a bare name is a path in its root directory.
    try checkFat(c.f_open(&file, name, c.FA_READ));
    defer _ = c.f_close(&file);

    const memory: [*]u8 = @ptrCast(c.heap_caps_malloc(size, c.MALLOC_CAP_SPIRAM) orelse return error.OutOfMemory);
    errdefer c.heap_caps_free(memory);
    var bytes_read: c.UINT = 0;
    try checkFat(c.f_read(&file, memory, size, &bytes_read));
    if (bytes_read != size) return error.TruncatedFile;
    return memory[0..size];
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
