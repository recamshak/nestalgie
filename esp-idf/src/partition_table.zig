//! Partitions of a disk with 512-byte sectors, in a GUID Partition Table (GPT) or a master boot record (MBR).
//! Every `disk` parameter provides `readSector(index: u32, sector: *Sector) !void`.
const std = @import("std");

pub const Sector = [512]u8;

pub const Error = error{ MissingGptHeader, UnsupportedGptEntrySize, NoPartition, InvalidPartition, PartitionOutOfReach };

pub const SectorRange = struct {
    first: u32,
    count: u32,

    pub fn contains(self: SectorRange, other: SectorRange) bool {
        if (other.first < self.first) return false;
        return @as(u64, other.first - self.first) + other.count <= self.count;
    }
};

const mbr_entries_offset = 446;
const mbr_entry_size = 16;
const mbr_entry_count = 4;
const mbr_type_offset = 4;
const protective_mbr_type = 0xEE;
const gpt_entry_size = 128;
const gpt_entries_per_sector = @sizeOf(Sector) / gpt_entry_size;

/// Returns the primary MBR partition that starts at `first_sector`, or null when there is none.
pub fn mbrPartitionAt(disk: anytype, first_sector: u32) !?SectorRange {
    var sector: Sector = undefined;
    try disk.readSector(0, &sector);
    for (0..mbr_entry_count) |entry_index| {
        const entry = sector[mbr_entries_offset + entry_index * mbr_entry_size ..][0..mbr_entry_size];
        const partition: SectorRange = .{
            .first = std.mem.readInt(u32, entry[8..12], .little),
            .count = std.mem.readInt(u32, entry[12..16], .little),
        };
        if (partition.first == first_sector and partition.count > 0) return partition;
    }
    return null;
}

/// Returns the first partition, or null when the disk has no GPT.
pub fn firstGptPartition(disk: anytype) !?SectorRange {
    var sector: Sector = undefined;
    try disk.readSector(0, &sector);
    if (sector[mbr_entries_offset + mbr_type_offset] != protective_mbr_type) return null;

    try disk.readSector(1, &sector);
    if (!std.mem.startsWith(u8, &sector, "EFI PART")) return error.MissingGptHeader;
    const entries_start: u64 = try sectorIndex(std.mem.readInt(u64, sector[72..80], .little));
    const entry_count = std.mem.readInt(u32, sector[80..84], .little);
    if (std.mem.readInt(u32, sector[84..88], .little) != gpt_entry_size) return error.UnsupportedGptEntrySize;

    for (0..entry_count) |entry_index| {
        const index_in_sector = entry_index % gpt_entries_per_sector;
        if (index_in_sector == 0) try disk.readSector(try sectorIndex(entries_start + entry_index / gpt_entries_per_sector), &sector);
        const entry = sector[index_in_sector * gpt_entry_size ..][0..gpt_entry_size];
        const type_guid = entry[0..16];
        if (std.mem.allEqual(u8, type_guid, 0)) continue;
        const first = try sectorIndex(std.mem.readInt(u64, entry[32..40], .little));
        const last = try sectorIndex(std.mem.readInt(u64, entry[40..48], .little));
        if (last < first) return error.InvalidPartition;
        return .{ .first = first, .count = try sectorIndex(@as(u64, last) - first + 1) };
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

    fn addPartition(self: *TestDisk, entry_index: usize, first: u64, last: u64) void {
        const entry = self.sectors[2 + entry_index / 4][entry_index % 4 * 128 ..][0..128];
        entry[0] = 0xA2;
        std.mem.writeInt(u64, entry[32..40], first, .little);
        std.mem.writeInt(u64, entry[40..48], last, .little);
    }
};

test "a disk without a protective MBR has no GPT, even with a stale header" {
    var disk: TestDisk = .initGpt();
    disk.addPartition(0, 2048, 4095);
    disk.sectors[0][450] = 0x0C;
    try std.testing.expectEqual(null, try firstGptPartition(&disk));
}

test "the first used entry is the first partition, and its last sector belongs to it" {
    var disk: TestDisk = .initGpt();
    disk.addPartition(5, 4096, 8191);
    try std.testing.expectEqual(SectorRange{ .first = 4096, .count = 4096 }, try firstGptPartition(&disk));
    disk.addPartition(0, 2048, 2048);
    try std.testing.expectEqual(SectorRange{ .first = 2048, .count = 1 }, try firstGptPartition(&disk));
}

test "unusable tables are rejected" {
    var disk: TestDisk = .initGpt();
    try std.testing.expectError(error.NoPartition, firstGptPartition(&disk));
    disk.addPartition(0, 1 << 32, 1 << 33);
    try std.testing.expectError(error.PartitionOutOfReach, firstGptPartition(&disk));
    disk.addPartition(0, 2048, 2047);
    try std.testing.expectError(error.InvalidPartition, firstGptPartition(&disk));
    disk.sectors[1][84] = 0;
    try std.testing.expectError(error.UnsupportedGptEntrySize, firstGptPartition(&disk));
    disk.sectors[1][0] = 0;
    try std.testing.expectError(error.MissingGptHeader, firstGptPartition(&disk));
}

test "an MBR partition is found by its first sector" {
    var disk: TestDisk = .{};
    disk.sectors[0][446..462].* = .{ 0, 0, 0, 0, 0x0C, 0, 0, 0, 0x00, 0x08, 0, 0, 0x00, 0x10, 0, 0 };
    disk.sectors[0][494..510].* = .{ 0, 0, 0, 0, 0x0C, 0, 0, 0, 0x00, 0x18, 0, 0, 0x00, 0x00, 1, 0 };
    try std.testing.expectEqual(SectorRange{ .first = 0x800, .count = 0x1000 }, try mbrPartitionAt(&disk, 0x800));
    try std.testing.expectEqual(SectorRange{ .first = 0x1800, .count = 0x10000 }, try mbrPartitionAt(&disk, 0x1800));
    try std.testing.expectEqual(null, try mbrPartitionAt(&disk, 0x801));
    try std.testing.expectEqual(null, try mbrPartitionAt(&disk, 0));
}

test "a partition contains only the sectors between its first and its last" {
    const partition: SectorRange = .{ .first = 2048, .count = 100 };
    try std.testing.expect(partition.contains(.{ .first = 2048, .count = 100 }));
    try std.testing.expect(partition.contains(.{ .first = 2147, .count = 1 }));
    try std.testing.expect(!partition.contains(.{ .first = 2047, .count = 2 }));
    try std.testing.expect(!partition.contains(.{ .first = 2147, .count = 2 }));
    try std.testing.expect(!partition.contains(.{ .first = std.math.maxInt(u32), .count = std.math.maxInt(u32) }));
}
