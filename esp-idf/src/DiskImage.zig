//! Disk in memory with one FAT32 volume, for the host tests of `fat_files.zig`.
const std = @import("std");
const c = @import("idf_c");
const fat_files = @import("fat_files.zig");

const DiskImage = @This();

pub const cluster_size = @sizeOf(Sector);

const Sector = [512]u8;

/// FAT32 needs at least 65525 clusters.
const sector_count = 80 * 1024;

/// Content of the clusters that were never written, because the free clusters of a used card are not zero.
/// `f_readdir` returns a folder entry made of this byte as a file.
const stale_byte = 0xaa;

sectors: []Sector,

pub const Fault = enum {
    /// Neither the chosen write nor any later one is stored.
    power_loss,
    /// The chosen write is not stored, nor the rest of its `disk_write` call. Later calls succeed.
    write_error,
};

const PlannedFault = struct {
    fault: Fault,
    /// The value of `write_count` at the chosen write.
    write: usize,
};

/// The FatFs disk driver callbacks receive no context pointer.
var mounted_sectors: []Sector = &.{};
var volume: c.FATFS = .{};
/// Number of sector writes since `init`, including those that failed.
var write_count: usize = 0;
var planned_fault: ?PlannedFault = null;

/// Returns a mounted and empty volume. Only one image can exist at a time.
pub fn init() !DiskImage {
    const self: DiskImage = .{ .sectors = try std.testing.allocator.alloc(Sector, sector_count) };
    errdefer std.testing.allocator.free(self.sectors);
    @memset(self.sectors, @splat(stale_byte));
    mounted_sectors = self.sectors;
    write_count = 0;
    planned_fault = null;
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

/// Drops everything that FatFs holds in memory, as the firmware does after every operation. Later writes succeed again.
pub fn remount(_: DiskImage) !void {
    planned_fault = null;
    try fat_files.check(c.f_mount(null, fat_files.root_path, 0));
    try mount();
}

/// Makes a sector write fail, after `successful_writes` more that succeed.
pub fn planFault(_: DiskImage, fault: Fault, successful_writes: usize) void {
    planned_fault = .{ .fault = fault, .write = write_count + successful_writes };
}

pub fn writeCount(_: DiskImage) usize {
    return write_count;
}

/// Creates a file that occupies `count` clusters, without writing its contents.
pub fn reserveClusters(_: DiskImage, path: [*:0]const u8, count: u32) !void {
    var file: c.FIL = .{};
    try fat_files.check(c.f_open(&file, path, c.FA_WRITE | c.FA_CREATE_NEW));
    const seek_result = c.f_lseek(&file, count * cluster_size);
    const close_result = c.f_close(&file);
    try fat_files.check(seek_result);
    // On a full volume, `f_lseek` stops early without an error.
    try std.testing.expectEqual(count * cluster_size, file.obj.objsize);
    try fat_files.check(close_result);
}

pub fn freeClusterCount(_: DiskImage) !u32 {
    // The count stored on the disk can be wrong after a fault. An invalid value makes `f_getfree` count the clusters.
    volume.free_clst = std.math.maxInt(u32);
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
    const source: []const Sector = @ptrCast(buffer[0 .. count * @sizeOf(Sector)]);
    for (mounted_sectors[sector..][0..count], source) |*stored, *written| {
        defer write_count += 1;
        if (currentWriteFails()) return c.RES_ERROR;
        stored.* = written.*;
    }
    return c.RES_OK;
}

fn currentWriteFails() bool {
    const planned = planned_fault orelse return false;
    return switch (planned.fault) {
        .power_loss => write_count >= planned.write,
        .write_error => write_count == planned.write,
    };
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
