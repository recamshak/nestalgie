//! Disk in memory with one FAT32 volume, for the host tests of `fat_files.zig`.
const std = @import("std");
const c = @import("idf_c");
const fat_files = @import("fat_files.zig");

const DiskImage = @This();

pub const cluster_size = @sizeOf(Sector);

const Sector = [512]u8;

/// FAT32 needs at least 65525 clusters.
const sector_count = 80 * 1024;

sectors: []Sector,

/// The FatFs disk driver callbacks receive no context pointer.
var mounted_sectors: []Sector = &.{};
var volume: c.FATFS = .{};

/// Returns a mounted and empty volume. Only one image can exist at a time.
pub fn init() !DiskImage {
    const self: DiskImage = .{ .sectors = try std.testing.allocator.alloc(Sector, sector_count) };
    errdefer std.testing.allocator.free(self.sectors);
    @memset(self.sectors, @splat(0));
    mounted_sectors = self.sectors;
    c.ff_diskio_register(fat_files.drive_number, &disk_driver);
    errdefer c.ff_diskio_register(fat_files.drive_number, null);

    const format: c.MKFS_PARM = .{ .fmt = c.FM_FAT32 | c.FM_SFD, .n_fat = 2, .au_size = cluster_size };
    var buffer: [4096]u8 = undefined;
    try fat_files.check(c.f_mkfs(fat_files.root_path, &format, &buffer, buffer.len));
    try mount();
    return self;
}

pub fn deinit(self: DiskImage) void {
    fat_files.check(c.f_mount(null, fat_files.root_path, 0)) catch unreachable;
    c.ff_diskio_register(fat_files.drive_number, null);
    mounted_sectors = &.{};
    std.testing.allocator.free(self.sectors);
}

/// Drops everything that FatFs holds in memory, as the firmware does after every operation.
pub fn remount(_: DiskImage) !void {
    try fat_files.check(c.f_mount(null, fat_files.root_path, 0));
    try mount();
}

pub fn freeClusterCount(_: DiskImage) !u32 {
    var count: c.DWORD = 0;
    var file_system: [*c]c.FATFS = null;
    try fat_files.check(c.f_getfree(fat_files.root_path, &count, &file_system));
    return count;
}

fn mount() !void {
    const mount_now = 1;
    try fat_files.check(c.f_mount(&volume, fat_files.root_path, mount_now));
}

const disk_driver: c.ff_diskio_impl_t = .{
    .init = diskStatus,
    .status = diskStatus,
    .read = readDisk,
    .write = writeDisk,
    .ioctl = controlDisk,
};

fn diskStatus(_: u8) callconv(.c) c.DSTATUS {
    return 0;
}

fn readDisk(_: u8, buffer: [*c]u8, sector: u32, count: c.UINT) callconv(.c) c.DRESULT {
    const source: []const u8 = @ptrCast(mounted_sectors[sector..][0..count]);
    @memcpy(buffer[0..source.len], source);
    return c.RES_OK;
}

fn writeDisk(_: u8, buffer: [*c]const u8, sector: u32, count: c.UINT) callconv(.c) c.DRESULT {
    const destination: []u8 = @ptrCast(mounted_sectors[sector..][0..count]);
    @memcpy(destination, buffer[0..destination.len]);
    return c.RES_OK;
}

fn controlDisk(_: u8, command: u8, result: ?*anyopaque) callconv(.c) c.DRESULT {
    switch (command) {
        c.CTRL_SYNC => return c.RES_OK,
        // Only `f_mkfs` asks for the size of the disk.
        c.GET_SECTOR_COUNT => {
            const count: *c.LBA_t = @ptrCast(@alignCast(result));
            count.* = @intCast(mounted_sectors.len);
            return c.RES_OK;
        },
        else => return c.RES_PARERR,
    }
}
