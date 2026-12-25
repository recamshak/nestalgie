//! The main loop of frontends that can read files. It switches between the menu and the game.
const std = @import("std");
const AudioOutput = @import("./apu.zig").AudioOutput;
const Cartridge = @import("./cartridge.zig").Cartridge;
const Controller = @import("./controller.zig");
const frontend_contract = @import("./frontend.zig");
const FolderListing = frontend_contract.FolderListing;
const LoopControl = frontend_contract.LoopControl;
const Menu = @import("./menu.zig");
const Nes = @import("./nes.zig").Nes;

const menu_frames_per_second = 60;

pub fn MainLoop(comptime Frontend: type) type {
    comptime frontend_contract.assertReadsFiles(Frontend);
    return struct {
        const Self = @This();

        frontend: *Frontend,
        allocator: std.mem.Allocator,
        audio: AudioOutput,
        /// Silent samples the menu has written into `audio.buffer`.
        silence_fill: usize = 0,
        screen: enum { menu, game } = .menu,
        menu: Menu,
        /// Owned by `allocator`. The cartridge of `nes` points into it.
        rom: []const u8 = &.{},
        cartridge_memory: Cartridge.Memory = .{},
        nes: Nes(Frontend) = undefined,

        /// Initializes in place because the game keeps pointers into `self`. `allocator` holds the ROM and the
        /// file names. Call `openMenu` or `startGame` before `run`.
        pub fn init(self: *Self, frontend: *Frontend, allocator: std.mem.Allocator, folder: Menu.Folder, audio: AudioOutput) void {
            self.* = .{
                .frontend = frontend,
                .allocator = allocator,
                .audio = audio,
                .menu = .init(allocator, folder),
            };
        }

        pub fn deinit(self: *Self) void {
            self.menu.deinit();
            self.allocator.free(self.rom);
        }

        pub fn openMenu(self: *Self) void {
            self.menu.load(self.frontend);
            self.screen = .menu;
        }

        /// Starts the game from a cold start. It receives no buttons until all of them are released.
        pub fn startGame(self: *Self, path: []const u8) !void {
            const rom = try self.frontend.readFile(path, self.allocator);
            errdefer self.allocator.free(rom);
            const cartridge = try Cartridge.load(rom, &self.cartridge_memory);

            self.allocator.free(self.rom);
            self.rom = rom;
            self.cartridge_memory = .{};
            self.nes.init(self.frontend, cartridge, self.audio);
            self.nes.controller1_connected = false;
            self.screen = .game;
        }

        /// Runs until the frontend stops it. `Frontend.swapAudioBuffer` paces both the menu and the game.
        pub fn run(self: *Self) void {
            while (self.frontend.pollInput() == .keep_running) {
                switch (self.screen) {
                    .menu => self.runMenuFrame(),
                    .game => {
                        if (self.frontend.fetchController1() == Controller.Status{}) self.nes.controller1_connected = true;
                        self.nes.runFrontendFrame();
                    },
                }
            }
        }

        fn runMenuFrame(self: *Self) void {
            if (self.frontend.drawNextFrame()) {
                self.menu.draw(self.frontend);
                self.frontend.presentFrame();
            }
            self.playSilentFrame();
            switch (self.menu.update(self.frontend.fetchController1())) {
                .none => {},
                .reload => self.menu.load(self.frontend),
                .start => |file_name| self.startSelectedGame(file_name) catch |err| {
                    std.log.warn("cannot start '{s}': {t}", .{ file_name, err });
                    self.menu.showError(err);
                },
            }
        }

        fn startSelectedGame(self: *Self, file_name: []const u8) !void {
            const path = try std.mem.concat(self.allocator, u8, &.{ self.menu.currentPath(), "/", file_name });
            defer self.allocator.free(path);
            try self.startGame(path);
        }

        fn playSilentFrame(self: *Self) void {
            for (0..self.audio.sample_rate / menu_frames_per_second) |_| {
                self.audio.buffer[self.silence_fill] = 0;
                self.silence_fill += 1;
                if (self.silence_fill == self.audio.buffer.len) {
                    self.audio.buffer = self.frontend.swapAudioBuffer(self.audio.buffer);
                    self.silence_fill = 0;
                }
            }
        }
    };
}

const font = @import("./font.zig");
const buildRom = @import("./test_harness.zig").buildRom;

/// Keeps the last drawn picture and serves files from memory.
const TestFrontend = struct {
    const black = 0x0F;
    const white = 0x30;

    const File = struct {
        name: []const u8,
        /// Null makes the file unreadable.
        contents: ?[]const u8 = "",
    };

    const Folder = struct {
        path: []const u8,
        /// Null makes the folder unreadable.
        files: ?[]const File = &.{},
    };

    palette: [64]u8 = std.simd.iota(u8, 64),
    /// Subfolders are the folders whose path is one level deeper.
    folders: []const Folder,
    controller1: Controller.Status = .{},
    frames_left: usize = 0,
    picture: [240][256]u8 = undefined,
    audio_buffer: [256]i16 = undefined,
    handed_over_samples: usize = 0,

    pub fn beginScanline(self: *TestFrontend, y: u8) *[256]u8 {
        return &self.picture[y];
    }

    pub fn endScanline(_: *TestFrontend, _: u8) void {}

    pub fn swapAudioBuffer(self: *TestFrontend, filled: []i16) []i16 {
        self.handed_over_samples += filled.len;
        return filled;
    }

    pub fn fetchController1(self: *TestFrontend) Controller.Status {
        return self.controller1;
    }

    pub fn pollInput(self: *TestFrontend) LoopControl {
        if (self.frames_left == 0) return .stop;
        self.frames_left -= 1;
        return .keep_running;
    }

    pub fn drawNextFrame(_: *TestFrontend) bool {
        return true;
    }

    pub fn presentFrame(_: *TestFrontend) void {}

    pub fn listFolder(self: *TestFrontend, path: []const u8, listing: *FolderListing) anyerror!void {
        const files = try self.filesIn(path);
        for (files) |file| try listing.addFile(file.name);
        for (self.folders) |folder| {
            const parent = std.fs.path.dirnamePosix(folder.path) orelse continue;
            if (std.mem.eql(u8, parent, path)) try listing.addFolder(std.fs.path.basenamePosix(folder.path));
        }
    }

    pub fn readFile(self: *TestFrontend, path: []const u8, allocator: std.mem.Allocator) anyerror![]u8 {
        const files = try self.filesIn(std.fs.path.dirnamePosix(path) orelse return error.FileNotFound);
        for (files) |file| {
            if (!std.mem.eql(u8, std.fs.path.basenamePosix(path), file.name)) continue;
            return allocator.dupe(u8, file.contents orelse return error.AccessDenied);
        }
        return error.FileNotFound;
    }

    fn filesIn(self: *TestFrontend, path: []const u8) ![]const File {
        for (self.folders) |folder| {
            if (std.mem.eql(u8, folder.path, path)) return folder.files orelse error.AccessDenied;
        }
        return error.FileNotFound;
    }
};

/// Drives a `MainLoop` through controller input and reads the text of the picture.
const TestSystem = struct {
    const Line = struct { text: []const u8, highlighted: bool };

    frontend: TestFrontend,
    main_loop: MainLoop(TestFrontend),
    line_buffer: [30]u8,
    /// Used by `openMenu` only.
    starting_folder: [1]TestFrontend.Folder,

    fn init(self: *TestSystem, folders: []const TestFrontend.Folder) void {
        std.testing.log_level = .err;
        self.frontend = .{ .folders = folders };
        self.main_loop.init(&self.frontend, std.testing.allocator, .{ .path = "games", .name = "My games" }, .{
            .sample_rate = 44_100,
            .buffer = &self.frontend.audio_buffer,
        });
    }

    fn openMenu(self: *TestSystem, files: ?[]const TestFrontend.File) void {
        self.starting_folder = .{.{ .path = "games", .files = files }};
        self.openMenuWithFolders(&self.starting_folder);
    }

    /// The menu starts in the folder `games`.
    fn openMenuWithFolders(self: *TestSystem, folders: []const TestFrontend.Folder) void {
        self.init(folders);
        self.main_loop.openMenu();
        self.hold(.{}, 1);
    }

    fn deinit(self: *TestSystem) void {
        self.main_loop.deinit();
    }

    fn hold(self: *TestSystem, buttons: Controller.Status, frames: usize) void {
        self.frontend.controller1 = buttons;
        self.frontend.frames_left = frames;
        self.main_loop.run();
    }

    fn press(self: *TestSystem, buttons: Controller.Status) void {
        self.hold(buttons, 1);
        self.hold(.{}, 1);
    }

    fn line(self: *TestSystem, index: usize) !Line {
        const top = 8 + index * 8;
        const highlighted = self.frontend.picture[top + 7][8 + 29 * 8 + 7] == TestFrontend.white;
        const ink: u8 = if (highlighted) TestFrontend.black else TestFrontend.white;
        for (&self.line_buffer, 0..) |*char, column| {
            var glyph: font.Glyph = @splat(0);
            for (&glyph, 0..) |*bits, y| {
                for (self.frontend.picture[top + y][8 + column * 8 ..][0..8], 0..) |pixel, x| {
                    if (pixel == ink) bits.* |= @as(u8, 1) << @intCast(x);
                }
            }
            char.* = for (' '..'~' + 1) |candidate| {
                if (std.mem.eql(u8, &glyph, &font.glyph(@intCast(candidate)))) break @intCast(candidate);
            } else return error.UnknownGlyph;
        }
        return .{ .text = std.mem.trimEnd(u8, &self.line_buffer, " "), .highlighted = highlighted };
    }

    fn expectLine(self: *TestSystem, index: usize, text: []const u8) !void {
        try std.testing.expectEqualStrings(text, (try self.line(index)).text);
    }

    fn expectSelected(self: *TestSystem, index: usize, text: []const u8) !void {
        const selected = try self.line(index);
        try std.testing.expectEqualStrings(text, selected.text);
        try std.testing.expect(selected.highlighted);
    }
};

/// Sets $00 to 1 once button A reads as down, and increments $01 on every read.
const record_a_presses = [_]u8{
    0xA9, 0x01, 0x8D, 0x16, 0x40, // $C100: LDA #1; STA $4016
    0xAD, 0x16, 0x40, // LDA $4016
    0x05, 0x00, 0x85, 0x00, // ORA $00; STA $00
    0xE6, 0x01, // INC $01
    0x4C, 0x00, 0xC1, // JMP $C100
};

test "the menu lists only the .nes files, sorted without regard to case" {
    var system: TestSystem = undefined;
    system.openMenu(&.{
        .{ .name = "zelda.nes" },
        .{ .name = "readme.txt" },
        .{ .name = "Mario (E).nes" },
        .{ .name = "mario.NES" },
        .{ .name = "Asterix.nes" },
        .{ .name = "archive.nes.7z" },
    });
    defer system.deinit();

    try system.expectLine(0, "My games");
    try system.expectSelected(2, "Asterix");
    try system.expectLine(3, "mario");
    try system.expectLine(4, "Mario (E)");
    try system.expectLine(5, "zelda");
    try system.expectLine(6, "");
}

test "Up and Down scroll by one entry, and Left and Right by a page of 24" {
    var names: [60][6]u8 = undefined;
    var files: [60]TestFrontend.File = undefined;
    for (&names, &files, 0..) |*name, *file, i| {
        file.* = .{ .name = try std.fmt.bufPrint(name, "{d:0>2}.nes", .{i}) };
    }
    var system: TestSystem = undefined;
    system.openMenu(&files);
    defer system.deinit();

    system.press(.{ .up = 1 });
    try system.expectSelected(2, "00");
    for (0..24) |_| system.press(.{ .down = 1 });
    try system.expectLine(2, "01");
    try system.expectSelected(25, "24");
    system.press(.{ .right = 1 });
    try system.expectLine(2, "25");
    try system.expectSelected(25, "48");
    system.press(.{ .right = 1 });
    try system.expectLine(2, "36");
    try system.expectSelected(25, "59");
    system.press(.{ .left = 1 });
    try system.expectLine(2, "12");
    try system.expectSelected(25, "35");
    for (0..24) |_| system.press(.{ .up = 1 });
    try system.expectSelected(2, "11");
    system.press(.{ .left = 1 });
    try system.expectSelected(2, "00");
}

test "long names are cut off and characters outside ASCII display as one question mark" {
    var system: TestSystem = undefined;
    system.openMenu(&.{
        .{ .name = "1 A name that is longer than thirty characters.nes" },
        .{ .name = "2 Pokémon 日本.nes" },
        .{ .name = "3 Latin-1 \xE9\x80.nes" },
    });
    defer system.deinit();

    try system.expectLine(2, "1 A name that is longer than t");
    try system.expectLine(3, "2 Pok?mon ??");
    try system.expectLine(4, "3 Latin-1 ??");
}

test "nothing is drawn outside rows 8 to 231" {
    var files: [40]TestFrontend.File = @splat(.{ .name = "WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW.nes" });
    var system: TestSystem = undefined;
    system.openMenu(&files);
    defer system.deinit();

    const blank: [256]u8 = @splat(TestFrontend.black);
    for (system.frontend.picture[0..8]) |row| try std.testing.expectEqualSlices(u8, &blank, &row);
    for (system.frontend.picture[232..]) |row| try std.testing.expectEqualSlices(u8, &blank, &row);
}

test "the menu hands over one frame of samples per frame, which paces it like a game" {
    var system: TestSystem = undefined;
    system.openMenu(&.{});
    defer system.deinit();
    system.frontend.handed_over_samples = 0;

    system.hold(.{}, 60);

    try std.testing.expectApproxEqAbs(44_100, @as(f64, @floatFromInt(system.frontend.handed_over_samples)), 256);
}

test "a game started from the menu receives no buttons until all of them are released" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenu(&.{ .{ .name = "a.nes" }, .{ .name = "b é.nes", .contents = &rom } });
    defer system.deinit();
    system.press(.{ .down = 1 });

    const ram = &system.main_loop.nes.internal_ram;
    system.hold(.{ .a = 1 }, 3);
    try std.testing.expect(ram[1] > 0);
    system.hold(.{ .a = 1, .right = 1 }, 1);
    system.hold(.{ .a = 1 }, 1);
    try std.testing.expectEqual(0, ram[0]);

    system.hold(.{}, 1);
    system.hold(.{ .a = 1 }, 1);
    try std.testing.expectEqual(1, ram[0]);
}

test "a game that cannot start shows an error and the menu stays usable" {
    const unsupported = buildRom(255, 1, &.{});
    const working = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenu(&.{
        .{ .name = "1.nes", .contents = &unsupported },
        .{ .name = "2.nes", .contents = "not a ROM" },
        .{ .name = "3.nes", .contents = null },
        .{ .name = "4.nes", .contents = &working },
    });
    defer system.deinit();

    const hints = "A: start  L/R: page";
    try system.expectLine(27, hints);
    for ([_][]const u8{ "Unsupported mapper", "Not an iNES file", "Cannot read file" }) |message| {
        system.press(.{ .a = 1 });
        try system.expectLine(27, message);
        system.press(.{ .down = 1 });
        try system.expectLine(27, hints);
    }
    system.press(.{ .a = 1 });
    try std.testing.expectEqual(.game, system.main_loop.screen);
}

test "an empty folder shows a message" {
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "readme.txt" }});
    defer system.deinit();

    system.press(.{ .a = 1, .down = 1 });

    try system.expectLine(2, "No .nes files in this folder");
}

test "A retries a folder that cannot be read" {
    var system: TestSystem = undefined;
    system.openMenu(null);
    defer system.deinit();
    try system.expectLine(2, "");
    try system.expectLine(27, "Cannot read folder  A: retry");

    system.starting_folder[0].files = &.{.{ .name = "mario.nes" }};
    system.press(.{ .a = 1 });

    try system.expectSelected(2, "mario");
}

test "folders are listed before games with a slash that stays visible when the name is cut off" {
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{
        .{ .path = "games", .files = &.{.{ .name = "asterix.nes" }} },
        .{ .path = "games/puzzle" },
        .{ .path = "games/puzzle/nested" },
        .{ .path = "games/A folder name longer than thirty characters" },
        .{ .path = "games/Platform.nes" },
    });
    defer system.deinit();

    try system.expectSelected(2, "A folder name longer than thi/");
    try system.expectLine(3, "Platform.nes/");
    try system.expectLine(4, "puzzle/");
    try system.expectLine(5, "asterix");
    try system.expectLine(6, "");
}

test "A opens a folder and B goes up to the starting folder, selecting the first entry" {
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{
        .{ .path = "games", .files = &.{.{ .name = "zelda.nes" }} },
        .{ .path = "games/action" },
        .{ .path = "games/puzzle", .files = &.{.{ .name = "tetris.nes" }} },
        .{ .path = "games/puzzle/empty" },
    });
    defer system.deinit();
    try system.expectLine(27, "A: open  L/R: page");

    system.press(.{ .down = 1 });
    system.press(.{ .a = 1 });
    try system.expectLine(0, "puzzle");
    try system.expectSelected(2, "empty/");
    try system.expectLine(3, "tetris");
    try system.expectLine(27, "A: open  B: up  L/R: page");
    system.press(.{ .down = 1 });
    try system.expectLine(27, "A: start  B: up  L/R: page");

    system.press(.{ .up = 1 });
    system.press(.{ .a = 1 });
    try system.expectLine(0, "empty");
    try system.expectLine(2, "No .nes files in this folder");
    try system.expectLine(27, "B: up");

    system.press(.{ .b = 1 });
    try system.expectLine(0, "puzzle");
    system.press(.{ .b = 1 });
    try system.expectLine(0, "My games");
    try system.expectSelected(2, "action/");

    system.press(.{ .down = 1 });
    system.press(.{ .b = 1 });
    try system.expectLine(0, "My games");
    try system.expectSelected(3, "puzzle/");
}

test "a game in a nested folder starts" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{
        .{ .path = "games" },
        .{ .path = "games/a" },
        .{ .path = "games/a/b", .files = &.{.{ .name = "mario.nes", .contents = &rom }} },
    });
    defer system.deinit();

    for (0..3) |_| system.press(.{ .a = 1 });

    try std.testing.expectEqual(.game, system.main_loop.screen);
}

test "B leaves a subfolder that cannot be read" {
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{ .{ .path = "games" }, .{ .path = "games/broken", .files = null } });
    defer system.deinit();

    system.press(.{ .a = 1 });
    try system.expectLine(0, "broken");
    try system.expectLine(27, "Cannot read  A: retry  B: up");

    system.press(.{ .b = 1 });
    try system.expectLine(0, "My games");
    try system.expectSelected(2, "broken/");
}
