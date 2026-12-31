//! Mounts the FAT volume of a disk for FatFs, and keeps the writes of FatFs inside the partition of the volume.
//! FatFs mounts the first FAT partition of a disk with an MBR, or a volume without a partition table. IDF builds FatFs without GPT
//! support, so on a GPT disk this module presents the first partition as the whole disk.
//! `fat_files.zig` handles the files on the mounted volume.
const std = @import("std");
const c = @import("idf_c");
const fat_files = @import("fat_files.zig");
const partition_table = @import("partition_table.zig");
const Sector = partition_table.Sector;
const SectorRange = partition_table.SectorRange;

/// Raw access to the sectors of a whole disk.
pub const Disk = struct {
    readSectors: *const fn (first: u32, sectors: []Sector) anyerror!void,
    /// Returns once the disk has stored the sectors.
    writeSectors: *const fn (first: u32, sectors: []const Sector) anyerror!void,

    pub fn readSector(self: Disk, index: u32, sector: *Sector) !void {
        return self.readSectors(index, @as(*[1]Sector, sector));
    }
};

pub const Access = enum { read_only, read_write };

/// The FatFs disk driver callbacks receive no context pointer.
var mounted_disk: Disk = undefined;
var first_sector: u32 = 0;
/// Null while the volume is mounted for reading.
var writable_sectors: ?SectorRange = null;
var volume: c.FATFS = .{};

/// Only one volume can be mounted at a time.
pub fn mount(disk: Disk, access: Access) !void {
    const gpt_partition = try partition_table.firstGptPartition(disk);
    mounted_disk = disk;
    first_sector = if (gpt_partition) |partition| partition.first else 0;
    writable_sectors = null;

    c.ff_diskio_register(fat_files.drive_number, &disk_driver);
    errdefer unmount() catch {};
    const mount_now = 1;
    try fat_files.check(c.f_mount(&volume, fat_files.root_path, mount_now));
    if (access == .read_write) writable_sectors = gpt_partition orelse try mountedMbrPartition();
}

/// Returns the whole disk if its volume is outside a partition.
fn mountedMbrPartition() !SectorRange {
    if (volume.volbase == 0) return .{ .first = 0, .count = std.math.maxInt(u32) };
    return try partition_table.mbrPartitionAt(mounted_disk, volume.volbase) orelse error.NoPartition;
}

/// Releases the disk even if it returns an error.
pub fn unmount() fat_files.FatError!void {
    defer c.ff_diskio_register(fat_files.drive_number, null);
    try fat_files.check(c.f_mount(null, fat_files.root_path, 0));
}

comptime {
    // FatFs asks the driver for the sector size only when it is built for several sizes.
    std.debug.assert(c.CONFIG_WL_SECTOR_SIZE == @sizeOf(Sector));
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

fn readDisk(_: u8, buffer: [*c]u8, sector: u32, count: c.UINT) callconv(.c) c.DRESULT {
    const sectors: [*]Sector = @ptrCast(buffer);
    mounted_disk.readSectors(first_sector + sector, sectors[0..count]) catch |err| {
        logFailure("read", sector, count, err);
        return c.RES_ERROR;
    };
    return c.RES_OK;
}

fn writeDisk(_: u8, buffer: [*c]const u8, sector: u32, count: c.UINT) callconv(.c) c.DRESULT {
    const sectors: [*]const Sector = @ptrCast(buffer);
    writeInsidePartition(first_sector +| sector, sectors[0..count]) catch |err| {
        logFailure("write", sector, count, err);
        return c.RES_ERROR;
    };
    return c.RES_OK;
}

/// Logs a warning instead of an error for the reason given in `fat_files.check`.
/// Inlining this into the callbacks would add 352 bytes of stack to every sector access.
noinline fn logFailure(operation: []const u8, sector: u32, count: c.UINT, err: anyerror) void {
    std.log.warn("cannot {s} {d} sectors at {d}: {t}", .{ operation, count, sector, err });
}

fn writeInsidePartition(first: u32, sectors: []const Sector) !void {
    const writable = writable_sectors orelse return error.WriteProtected;
    if (!writable.contains(.{ .first = first, .count = @intCast(sectors.len) })) return error.OutsidePartition;
    try mounted_disk.writeSectors(first, sectors);
}

fn controlDisk(_: u8, command: u8, _: ?*anyopaque) callconv(.c) c.DRESULT {
    return switch (command) {
        c.CTRL_SYNC => c.RES_OK,
        else => c.RES_PARERR,
    };
}

const DiskImage = @import("DiskImage.zig");

fn expectEqualSectors(expected: []const Sector, actual: []const Sector) !void {
    try std.testing.expectEqualSlices(u8, @ptrCast(expected), @ptrCast(actual));
}

test "files are written, read back and deleted inside the partition of every kind of disk" {
    const path = "0:/games/.save/smb/1.sav";
    const contents: [100_000]u8 = @splat(7);
    for (std.enums.values(DiskImage.PartitionTable)) |table| {
        errdefer std.debug.print("partition table: {t}\n", .{table});
        const image: DiskImage = try .init(table);
        defer image.deinit();
        const before = try std.testing.allocator.dupe(Sector, image.sectors);
        defer std.testing.allocator.free(before);

        try fat_files.writeFile(path, &contents, std.testing.allocator);
        try image.remount();
        const read_back = try fat_files.readFile(path, std.testing.allocator);
        defer std.testing.allocator.free(read_back);
        try std.testing.expectEqualSlices(u8, &contents, read_back);

        try fat_files.deleteFile(path, std.testing.allocator);
        try image.remount();
        try std.testing.expectError(error.FileNotFound, fat_files.readFile(path, std.testing.allocator));

        const partition = image.partition();
        const partition_end = partition.first + partition.count;
        try expectEqualSectors(before[0..partition.first], image.sectors[0..partition.first]);
        try expectEqualSectors(before[partition_end..], image.sectors[partition_end..]);
    }
}

test "a write beyond the end of a partition that is shorter than its volume fails and changes nothing there" {
    // Each rejected write logs a warning.
    std.testing.log_level = .err;
    const partition_sector_count = 3000;
    const contents: [partition_sector_count * @sizeOf(Sector)]u8 = @splat(7);
    for ([_]DiskImage.PartitionTable{ .mbr, .gpt }) |table| {
        errdefer std.debug.print("partition table: {t}\n", .{table});
        const image: DiskImage = try .init(table);
        defer image.deinit();
        image.shortenPartition(partition_sector_count);
        try image.remount();
        const partition_end = image.partition().first + partition_sector_count;
        const before = try std.testing.allocator.dupe(Sector, image.sectors[partition_end..]);
        defer std.testing.allocator.free(before);

        try fat_files.writeFile("0:/1.sav", "a save that fits", std.testing.allocator);
        const result = fat_files.writeFile("0:/2.sav", &contents, std.testing.allocator);
        try expectEqualSectors(before, image.sectors[partition_end..]);
        try std.testing.expectError(error.FatFsFailure, result);
    }
}

test "a volume mounted for reading rejects every write" {
    // Each rejected write logs a warning.
    std.testing.log_level = .err;
    const image: DiskImage = try .init(.none);
    defer image.deinit();
    try fat_files.writeFile("0:/1.sav", "save", std.testing.allocator);
    try image.remountReadOnly();
    const writes_before = image.writeCount();

    try std.testing.expectError(error.FatFsFailure, fat_files.writeFile("0:/2.sav", "save", std.testing.allocator));
    try std.testing.expectError(error.FatFsFailure, fat_files.deleteFile("0:/1.sav", std.testing.allocator));
    // FatFs checks `diskStatus` before it writes. The driver rejects a write without that check too.
    const sector: Sector = @splat(0);
    try std.testing.expectEqual(@as(c.DRESULT, c.RES_ERROR), writeDisk(fat_files.drive_number, &sector, 0, 1));
    try std.testing.expectEqual(writes_before, image.writeCount());
}
