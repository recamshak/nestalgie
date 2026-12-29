//! The numbered saves of one game, in `.save/<file name of the ROM without extension>/<number>.sav` next to its ROM.
const std = @import("std");
const FolderListing = @import("./frontend.zig").FolderListing;

const SaveFolder = @This();

const extension = ".sav";

allocator: std.mem.Allocator,
path: []const u8,

pub fn init(allocator: std.mem.Allocator, rom_path: []const u8) !SaveFolder {
    const file_name = std.fs.path.basename(rom_path);
    const parent = rom_path[0 .. rom_path.len - file_name.len];
    return .{
        .allocator = allocator,
        .path = try std.mem.concat(allocator, u8, &.{ parent, ".save/", std.fs.path.stem(file_name) }),
    };
}

pub fn deinit(self: SaveFolder) void {
    self.allocator.free(self.path);
}

/// Writes a new save and returns its number.
pub fn add(self: SaveFolder, frontend: anytype, save: []const u8) !u32 {
    const numbers = try self.listNumbers(frontend);
    defer self.allocator.free(numbers);
    const newest = if (numbers.len > 0) numbers[0] else 0;
    const number = try std.math.add(u32, newest, 1);
    const path = try self.filePath(number);
    defer self.allocator.free(path);
    try frontend.writeFile(path, save);
    return number;
}

/// The caller frees the result with the allocator of `self`.
pub fn read(self: SaveFolder, frontend: anytype, number: u32) ![]u8 {
    const path = try self.filePath(number);
    defer self.allocator.free(path);
    return frontend.readFile(path, self.allocator);
}

pub fn delete(self: SaveFolder, frontend: anytype, number: u32) !void {
    const path = try self.filePath(number);
    defer self.allocator.free(path);
    frontend.deleteFile(path) catch |err| switch (err) {
        // A deletion that failed on a write error can still have removed the file.
        error.FileNotFound => {},
        else => return err,
    };
}

/// Returns the numbers of the saves, newest first. The caller frees the result with the allocator of `self`.
pub fn listNumbers(self: SaveFolder, frontend: anytype) ![]u32 {
    var listing: FolderListing = .init(self.allocator);
    defer listing.deinit();
    frontend.listFolder(self.path, &listing) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    var numbers: std.ArrayList(u32) = .empty;
    defer numbers.deinit(self.allocator);
    for (listing.files.items) |file_name| {
        try numbers.append(self.allocator, parseNumber(file_name) orelse continue);
    }
    // The code of `std.mem.sort` takes about 13 KB of the internal RAM of the ESP32-S3.
    std.sort.heap(u32, numbers.items, {}, std.sort.desc(u32));
    return numbers.toOwnedSlice(self.allocator);
}

fn filePath(self: SaveFolder, number: u32) ![]u8 {
    return std.fmt.allocPrint(self.allocator, "{s}/{d}" ++ extension, .{ self.path, number });
}

/// Returns null for a name that `filePath` does not produce.
fn parseNumber(file_name: []const u8) ?u32 {
    if (!std.mem.endsWith(u8, file_name, extension)) return null;
    const digits = file_name[0 .. file_name.len - extension.len];
    if (digits.len == 0 or digits[0] == '0') return null;
    // `parseInt` accepts signs and underscores.
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return null;
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

test "the saves of a ROM are next to it, whatever its path looks like" {
    const cases = [_][2][]const u8{
        .{ "smb.nes", ".save/smb" },
        .{ "./a.b.nes", "./.save/a.b" },
        .{ "/roms/Mario (E).NES", "/roms/.save/Mario (E)" },
        .{ "/smb", "/.save/smb" },
        .{ "0:/action/smb.nes", "0:/action/.save/smb" },
    };
    for (cases) |case| {
        const folder: SaveFolder = try .init(std.testing.allocator, case[0]);
        defer folder.deinit();
        try std.testing.expectEqualStrings(case[1], folder.path);
    }
}

test "only the names of complete saves have a number" {
    try std.testing.expectEqual(1, parseNumber("1.sav"));
    try std.testing.expectEqual(120, parseNumber("120.sav"));
    for ([_][]const u8{ ".sav", "0.sav", "01.sav", "+1.sav", "1_0.sav", "1.sav.tmp", "1.tmp", "a1.sav", "4294967296.sav" }) |name| {
        try std.testing.expectEqual(null, parseNumber(name));
    }
}
