//! GUID Partition Table of a disk with 512-byte sectors.
const std = @import("std");

pub const Sector = [512]u8;

pub const Error = error{ MissingGptHeader, UnsupportedGptEntrySize, NoPartition, PartitionOutOfReach };

const first_mbr_partition_type_offset = 450;
const protective_mbr_type = 0xEE;
const entry_size = 128;
const entries_per_sector = @sizeOf(Sector) / entry_size;

/// Returns the first sector of the first partition, or null when the disk has no GPT.
/// `disk` provides `readSector(index: u32, sector: *Sector) !void`.
pub fn firstPartitionStart(disk: anytype) !?u32 {
    var sector: Sector = undefined;
    try disk.readSector(0, &sector);
    if (sector[first_mbr_partition_type_offset] != protective_mbr_type) return null;

    try disk.readSector(1, &sector);
    if (!std.mem.startsWith(u8, &sector, "EFI PART")) return error.MissingGptHeader;
    const entries_start: u64 = try sectorIndex(std.mem.readInt(u64, sector[72..80], .little));
    const entry_count = std.mem.readInt(u32, sector[80..84], .little);
    if (std.mem.readInt(u32, sector[84..88], .little) != entry_size) return error.UnsupportedGptEntrySize;

    for (0..entry_count) |entry_index| {
        const index_in_sector = entry_index % entries_per_sector;
        if (index_in_sector == 0) try disk.readSector(try sectorIndex(entries_start + entry_index / entries_per_sector), &sector);
        const entry = sector[index_in_sector * entry_size ..][0..entry_size];
        const type_guid = entry[0..16];
        if (!std.mem.allEqual(u8, type_guid, 0)) return try sectorIndex(std.mem.readInt(u64, entry[32..40], .little));
    }
    return error.NoPartition;
}

fn sectorIndex(value: u64) Error!u32 {
    return std.math.cast(u32, value) orelse error.PartitionOutOfReach;
}

const TestDisk = struct {
    sectors: [4]Sector = @splat(@splat(0)),

    pub fn readSector(self: *const TestDisk, index: u32, sector: *Sector) !void {
        sector.* = self.sectors[index];
    }

    /// The partition entries start in sector 2 and continue in sector 3.
    fn initGpt() TestDisk {
        var disk: TestDisk = .{};
        disk.sectors[0][450] = 0xEE;
        @memcpy(disk.sectors[1][0..8], "EFI PART");
        std.mem.writeInt(u64, disk.sectors[1][72..80], 2, .little);
        std.mem.writeInt(u32, disk.sectors[1][80..84], 8, .little);
        std.mem.writeInt(u32, disk.sectors[1][84..88], 128, .little);
        return disk;
    }

    fn addPartition(self: *TestDisk, entry_index: usize, start: u64) void {
        const entry = self.sectors[2 + entry_index / 4][entry_index % 4 * 128 ..][0..128];
        entry[0] = 0xA2;
        std.mem.writeInt(u64, entry[32..40], start, .little);
    }
};

test "a disk without a protective MBR has no GPT, even with a stale header" {
    var disk: TestDisk = .initGpt();
    disk.addPartition(0, 2048);
    disk.sectors[0][450] = 0x0C;
    try std.testing.expectEqual(null, try firstPartitionStart(&disk));
}

test "the first used entry is the first partition" {
    var disk: TestDisk = .initGpt();
    disk.addPartition(5, 4096);
    try std.testing.expectEqual(4096, try firstPartitionStart(&disk));
    disk.addPartition(0, 2048);
    try std.testing.expectEqual(2048, try firstPartitionStart(&disk));
}

test "unusable tables are rejected" {
    var disk: TestDisk = .initGpt();
    try std.testing.expectError(error.NoPartition, firstPartitionStart(&disk));
    disk.addPartition(0, 1 << 32);
    try std.testing.expectError(error.PartitionOutOfReach, firstPartitionStart(&disk));
    disk.sectors[1][84] = 0;
    try std.testing.expectError(error.UnsupportedGptEntrySize, firstPartitionStart(&disk));
    disk.sectors[1][0] = 0;
    try std.testing.expectError(error.MissingGptHeader, firstPartitionStart(&disk));
}
