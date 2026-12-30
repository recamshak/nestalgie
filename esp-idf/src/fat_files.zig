//! Files on the mounted FAT volume of drive `drive_number`, through FatFs.
//! The caller mounts the volume for the duration of each call. The firmware uses an SD card and the host tests a disk image.
//! Paths are UTF-8 and start with `root_path`.
const std = @import("std");
const nestalgie = @import("nestalgie");
const c = @import("idf_c");

pub const drive_number = 0;
pub const root_path = std.fmt.comptimePrint("{d}:", .{drive_number});

const temporary_file_suffix = ".tmp";

pub const FatError = error{ NoFatVolume, FileNotFound, PathAlreadyExists, SdCardFull, FatFsFailure };

/// Returns the path of the first file of the root folder, in directory order. The caller frees it.
pub fn firstFile(allocator: std.mem.Allocator) ![]u8 {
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

    // `f_open` allocates the sector buffer only when `buf` is null.
    var file: c.FIL = .{};
    try check(c.f_open(&file, path_z, c.FA_READ));
    defer _ = c.f_close(&file);
    const contents = try allocator.alloc(u8, file.obj.objsize);
    errdefer allocator.free(contents);
    std.log.info("reading {s}, {d} bytes", .{ path, contents.len });
    var bytes_read: c.UINT = 0;
    try check(c.f_read(&file, contents.ptr, contents.len, &bytes_read));
    if (bytes_read != contents.len) return error.TruncatedFile;
    return contents;
}

/// Implements `writeFile` of the frontend contract. `allocator` holds the paths passed to FatFs.
pub fn writeFile(path: []const u8, contents: []const u8, allocator: std.mem.Allocator) !void {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const temporary_path = try temporaryPath(path, allocator);
    defer allocator.free(temporary_path);

    try createParentFolders(path_z);
    writeNewFile(temporary_path, contents) catch |err| {
        _ = c.f_unlink(temporary_path);
        return err;
    };
    check(c.f_rename(temporary_path, path_z)) catch |err| {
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

    try deleteLeftoverOfRename(temporary_path, try firstCluster(path_z));
    const result = c.f_unlink(path_z);
    // `check` maps `FR_DENIED` to a full card.
    if (result == c.FR_DENIED) return error.ReadOnlyFile;
    try check(result);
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
    try check(c.f_unlink(temporary_path));
}

/// Leaves an empty file at `path` without freeing its clusters.
fn detachClusters(path: [*:0]const u8) FatError!void {
    var file: c.FIL = .{};
    try check(c.f_open(&file, path, c.FA_WRITE));
    file.obj.sclust = 0;
    file.obj.objsize = 0;
    // `f_close` only updates the directory entry of a file that was written to, even if the write is empty.
    var bytes_written: c.UINT = 0;
    const write_result = c.f_write(&file, "", 0, &bytes_written);
    const close_result = c.f_close(&file);
    try check(write_result);
    try check(close_result);
}

/// Returns 0 for a file without clusters.
fn firstCluster(path: [*:0]const u8) FatError!u32 {
    var file: c.FIL = .{};
    try check(c.f_open(&file, path, c.FA_READ));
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
        check(c.f_mkdir(path)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
}

/// Replaces the file an interrupted write left at `path`.
fn writeNewFile(path: [*:0]const u8, contents: []const u8) FatError!void {
    var file: c.FIL = .{};
    try check(c.f_open(&file, path, c.FA_WRITE | c.FA_CREATE_ALWAYS));
    var bytes_written: c.UINT = 0;
    const write_result = c.f_write(&file, contents.ptr, contents.len, &bytes_written);
    const close_result = c.f_close(&file);
    try check(write_result);
    // FatFs reports a full volume only through the number of bytes.
    if (bytes_written != contents.len) return error.SdCardFull;
    try check(close_result);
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
        try check(c.f_opendir(&self.directory, path));
    }

    fn close(self: *Folder) void {
        _ = c.f_closedir(&self.directory);
    }

    /// Never returns `.` and `..`, which FatFs leaves out.
    fn next(self: *Folder) FatError!?Entry {
        try check(c.f_readdir(&self.directory, &self.info));
        const name = std.mem.sliceTo(&self.info.fname, 0);
        if (name.len == 0) return null;
        return .{ .name = @ptrCast(name), .is_folder = self.info.fattrib & c.AM_DIR != 0 };
    }
};

/// Converts the result of a FatFs function. `f_unlink` also returns `FR_DENIED` for a read-only file, see `deleteFile`.
pub fn check(result: c.FRESULT) FatError!void {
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

const DiskImage = @import("DiskImage.zig");

fn expectFolder(path: []const u8, folders: []const []const u8, files: []const []const u8) !void {
    var listing: nestalgie.FolderListing = .init(std.testing.allocator);
    defer listing.deinit();
    try listFolder(path, &listing);
    try std.testing.expectEqualDeep(folders, listing.folders.items);
    try std.testing.expectEqualDeep(files, listing.files.items);
}

fn expectFile(path: []const u8, expected: []const u8) !void {
    const contents = try readFile(path, std.testing.allocator);
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualSlices(u8, expected, contents);
}

test "a file in missing folders with long non-ASCII names is written, listed, read back and deleted" {
    const folder = "0:/Jeux d'été/.save/Château – 悪魔城ドラキュラ";
    const name = "Première sauvegarde – 悪魔城.sav";
    // Several clusters, and a last one that is not full.
    var contents: [3 * DiskImage.cluster_size + 100]u8 = undefined;
    for (&contents, 0..) |*byte, index| byte.* = @truncate(index * 31 / 7);

    const image: DiskImage = try .init();
    defer image.deinit();
    try writeFile(folder ++ "/" ++ name, &contents, std.testing.allocator);
    try image.remount();
    try expectFolder("0:/Jeux d'été/.save", &.{"Château – 悪魔城ドラキュラ"}, &.{});
    try expectFolder(folder, &.{}, &.{name});
    try expectFile(folder ++ "/" ++ name, &contents);

    try deleteFile(folder ++ "/" ++ name, std.testing.allocator);
    try image.remount();
    try expectFolder(folder, &.{}, &.{});
    try std.testing.expectError(error.FileNotFound, readFile(folder ++ "/" ++ name, std.testing.allocator));
}

test "a full volume gives error.SdCardFull and keeps no temporary file" {
    const image: DiskImage = try .init();
    defer image.deinit();
    try writeFile("0:/saves/1.sav", "older save", std.testing.allocator);
    const filler = try std.testing.allocator.alloc(u8, (try image.freeClusterCount() - 1) * DiskImage.cluster_size);
    defer std.testing.allocator.free(filler);
    @memset(filler, 0);
    try writeFile("0:/filler", filler, std.testing.allocator);

    // The volume fills up after the first cluster of the file.
    const contents: [2 * DiskImage.cluster_size]u8 = @splat(1);
    try std.testing.expectError(error.SdCardFull, writeFile("0:/saves/2.sav", &contents, std.testing.allocator));
    try image.remount();
    try expectFolder("0:/saves", &.{}, &.{"1.sav"});
    try expectFile("0:/saves/1.sav", "older save");
    try std.testing.expectEqual(1, try image.freeClusterCount());

    // The parent folder takes the last cluster or does not fit at all.
    try std.testing.expectError(error.SdCardFull, writeFile("0:/new/1.sav", &contents, std.testing.allocator));
    try expectFolder("0:/new", &.{}, &.{});
    try std.testing.expectError(error.SdCardFull, writeFile("0:/newer/1.sav", &contents, std.testing.allocator));
    try expectFolder(root_path, &.{ "saves", "new" }, &.{"filler"});
}

test "a write to an existing path fails and keeps the file" {
    const image: DiskImage = try .init();
    defer image.deinit();
    try writeFile("0:/saves/1.sav", "older save", std.testing.allocator);
    try std.testing.expectError(error.PathAlreadyExists, writeFile("0:/saves/1.sav", "new save", std.testing.allocator));
    try image.remount();
    try expectFolder("0:/saves", &.{}, &.{"1.sav"});
    try expectFile("0:/saves/1.sav", "older save");
}
