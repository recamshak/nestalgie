//! Disk in memory with one FAT32 volume, for the host tests of `fat_files.zig` and `fat_volume.zig`.
const std = @import("std");
const c = @import("idf_c");
const fat_files = @import("fat_files.zig");
const fat_volume = @import("fat_volume.zig");
const partition_table = @import("partition_table.zig");
const Sector = partition_table.Sector;
const SectorRange = partition_table.SectorRange;

const DiskImage = @This();

pub const cluster_size = @sizeOf(Sector);

/// FAT32 needs at least 65525 clusters.
const volume_sector_count = 80 * 1024;

/// Sectors before and after the partition of a disk with a partition table.
const partition_margin = 4096;

pub const PartitionTable = enum { none, mbr, gpt };

/// Content of the clusters that were never written, because the free clusters of a used card are not zero.
/// `f_readdir` returns a folder entry made of this byte as a file.
const stale_byte = 0xaa;

/// The whole disk.
sectors: []Sector,
table: PartitionTable,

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

/// `fat_volume.Disk` passes no context pointer.
var mounted_sectors: []Sector = &.{};
/// Number of sector writes since `init`, including those that failed.
var write_count: usize = 0;
var planned_fault: ?PlannedFault = null;

/// Returns an empty volume mounted for reading and writing. Only one image can exist at a time.
pub fn init(table: PartitionTable) !DiskImage {
    const volume_sectors = partitionFor(table);
    const sector_count = volume_sectors.first + volume_sectors.count + volume_sectors.first;
    const self: DiskImage = .{ .sectors = try std.testing.allocator.alloc(Sector, sector_count), .table = table };
    errdefer std.testing.allocator.free(self.sectors);
    @memset(self.sectors, @splat(stale_byte));
    try format(self.sectors[volume_sectors.first..][0..volume_sectors.count]);
    self.writePartitionTable(volume_sectors);
    mounted_sectors = self.sectors;
    write_count = 0;
    planned_fault = null;
    try mount(.read_write);
    return self;
}

pub fn deinit(self: DiskImage) void {
    fat_volume.unmount() catch unreachable;
    mounted_sectors = &.{};
    std.testing.allocator.free(self.sectors);
}

/// Drops everything that FatFs holds in memory, as the firmware does after every operation. Later writes succeed again.
pub fn remount(_: DiskImage) !void {
    planned_fault = null;
    try fat_volume.unmount();
    try mount(.read_write);
}

pub fn remountReadOnly(_: DiskImage) !void {
    try fat_volume.unmount();
    try mount(.read_only);
}

fn mount(access: fat_volume.Access) !void {
    try fat_volume.mount(.{ .readSectors = readSectors, .writeSectors = writeSectors }, access);
}

/// Returns the sectors that `init` reserved for the volume, or the whole disk if it has no partition table.
pub fn partition(self: DiskImage) SectorRange {
    return partitionFor(self.table);
}

fn partitionFor(table: PartitionTable) SectorRange {
    return .{ .first = if (table == .none) 0 else partition_margin, .count = volume_sector_count };
}

/// Changes only the partition table, so the volume extends beyond its partition.
pub fn shortenPartition(self: DiskImage, sector_count: u32) void {
    self.writePartitionTable(.{ .first = self.partition().first, .count = sector_count });
}

fn writePartitionTable(self: DiskImage, range: SectorRange) void {
    const mbr = &self.sectors[0];
    const mbr_entry = mbr[446..462];
    switch (self.table) {
        .none => return,
        .mbr => {
            mbr.* = @splat(0);
            const fat32_type = 0x0C;
            mbr_entry[4] = fat32_type;
            std.mem.writeInt(u32, mbr_entry[8..12], range.first, .little);
            std.mem.writeInt(u32, mbr_entry[12..16], range.count, .little);
        },
        .gpt => {
            @memset(self.sectors[0..3], @splat(0));
            const protective_type = 0xEE;
            mbr_entry[4] = protective_type;
            std.mem.writeInt(u32, mbr_entry[8..12], 1, .little);
            std.mem.writeInt(u32, mbr_entry[12..16], @intCast(self.sectors.len - 1), .little);

            const header = &self.sectors[1];
            header[0..8].* = "EFI PART".*;
            const entries_sector = 2;
            std.mem.writeInt(u64, header[72..80], entries_sector, .little);
            std.mem.writeInt(u32, header[80..84], 4, .little);
            std.mem.writeInt(u32, header[84..88], 128, .little);

            const entry = self.sectors[entries_sector][0..128];
            const basic_data_guid = "\xA2\xA0\xD0\xEB\xE5\xB9\x33\x44\x87\xC0\x68\xB6\xB7\x26\x99\xC7";
            entry[0..16].* = basic_data_guid.*;
            std.mem.writeInt(u64, entry[32..40], range.first, .little);
            std.mem.writeInt(u64, entry[40..48], range.first + range.count - 1, .little);
        },
    }
    mbr[510..512].* = .{ 0x55, 0xAA };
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
    var count: c.DWORD = 0;
    var file_system: [*c]c.FATFS = null;
    try fat_files.check(c.f_getfree(fat_files.root_path, &count, &file_system));
    // The count stored on the disk can be wrong after a fault. An invalid value makes the second `f_getfree` count the clusters.
    file_system.*.free_clst = std.math.maxInt(u32);
    try fat_files.check(c.f_getfree(fat_files.root_path, &count, &file_system));
    return count;
}

fn readSectors(first: u32, sectors: []Sector) !void {
    @memcpy(sectors, mounted_sectors[first..][0..sectors.len]);
}

fn writeSectors(first: u32, sectors: []const Sector) !void {
    for (mounted_sectors[first..][0..sectors.len], sectors) |*stored, *written| {
        defer write_count += 1;
        if (currentWriteFails()) return error.PlannedFault;
        stored.* = written.*;
    }
}

fn currentWriteFails() bool {
    const planned = planned_fault orelse return false;
    return switch (planned.fault) {
        .power_loss => write_count >= planned.write,
        .write_error => write_count == planned.write,
    };
}

/// Creates a volume that fills `volume_sectors`. `fat_volume.zig` can only mount a volume that exists, so this has its own driver.
fn format(volume_sectors: []Sector) !void {
    FormatDriver.sectors = volume_sectors;
    c.ff_diskio_register(fat_files.drive_number, &FormatDriver.callbacks);
    defer c.ff_diskio_register(fat_files.drive_number, null);
    const options: c.MKFS_PARM = .{ .fmt = c.FM_FAT32 | c.FM_SFD, .n_fat = 2, .au_size = cluster_size };
    var buffer: [4096]u8 = undefined;
    try fat_files.check(c.f_mkfs(fat_files.root_path, &options, &buffer, buffer.len));
}

const FormatDriver = struct {
    var sectors: []Sector = &.{};

    const callbacks: c.ff_diskio_impl_t = .{
        .init = status,
        .status = status,
        .read = read,
        .write = write,
        .ioctl = control,
    };

    fn status(_: u8) callconv(.c) c.DSTATUS {
        return 0;
    }

    fn read(_: u8, buffer: [*c]u8, sector: u32, count: c.UINT) callconv(.c) c.DRESULT {
        const destination: [*]Sector = @ptrCast(buffer);
        @memcpy(destination[0..count], sectors[sector..][0..count]);
        return c.RES_OK;
    }

    fn write(_: u8, buffer: [*c]const u8, sector: u32, count: c.UINT) callconv(.c) c.DRESULT {
        const source: [*]const Sector = @ptrCast(buffer);
        @memcpy(sectors[sector..][0..count], source[0..count]);
        return c.RES_OK;
    }

    fn control(_: u8, command: u8, result: ?*anyopaque) callconv(.c) c.DRESULT {
        switch (command) {
            c.CTRL_SYNC => return c.RES_OK,
            c.GET_SECTOR_COUNT => {
                const count: *c.LBA_t = @ptrCast(@alignCast(result));
                count.* = @intCast(sectors.len);
                return c.RES_OK;
            },
            else => return c.RES_PARERR,
        }
    }
};
