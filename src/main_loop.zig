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
        const Screen = enum { menu, game };

        frontend: *Frontend,
        allocator: std.mem.Allocator,
        audio: AudioOutput,
        /// Samples already in `audio.buffer` while the menu is open. While a game runs, its APU tracks both.
        audio_buffer_fill: usize = 0,
        screen: Screen = .menu,
        menu: Menu,
        /// Hides the buttons from the menu and the game after a switch between them or a disconnection of the
        /// controller, until all are released.
        waiting_for_release: bool = true,
        controller_connected: bool = false,
        /// Owned by `allocator`. The cartridge of `nes` points into it. Empty until a game is loaded.
        rom: []const u8 = &.{},
        cartridge_memory: Cartridge.Memory = .{},
        nes: Nes(Frontend) = undefined,

        /// Initializes in place because the game keeps pointers into `self`. `allocator` holds the file
        /// names and the ROM, or two ROMs while a game replaces another. Call `openMenu` or `startGame` before `run`.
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

        /// Opens the menu in the starting folder. A running game is frozen.
        pub fn openMenu(self: *Self) void {
            if (self.screen == .game) {
                // The silence follows the samples the game has already written.
                self.audio.buffer = self.nes.apu.audio_buffer;
                self.audio_buffer_fill = self.nes.apu.audio_buffer_fill;
            }
            self.menu.open(self.frontend, self.isGameLoaded());
            self.switchTo(.menu);
        }

        fn resumeGame(self: *Self) void {
            self.nes.apu.audio_buffer = self.audio.buffer;
            self.nes.apu.audio_buffer_fill = self.audio_buffer_fill;
            self.switchTo(.game);
        }

        fn switchTo(self: *Self, screen: Screen) void {
            self.screen = screen;
            self.waiting_for_release = true;
        }

        fn isGameLoaded(self: *const Self) bool {
            return self.rom.len > 0;
        }

        /// Starts the game from a cold start while the menu is open or before `run`. It receives no buttons until all of them are
        /// released. On failure, the current game stays loaded.
        pub fn startGame(self: *Self, path: []const u8) !void {
            std.debug.assert(self.screen == .menu);
            const rom = try self.frontend.readFile(path, self.allocator);
            errdefer self.allocator.free(rom);
            const cartridge = try Cartridge.load(rom, &self.cartridge_memory);

            self.allocator.free(self.rom);
            self.rom = rom;
            self.cartridge_memory = .{};
            self.nes.init(self.frontend, cartridge, self.audio);
            self.switchTo(.game);
        }

        /// Runs until the frontend stops it. `Frontend.swapAudioBuffer` paces both the menu and the game.
        pub fn run(self: *Self) void {
            while (self.frontend.pollInput() == .keep_running) {
                const was_connected = self.controller_connected;
                var buttons = self.fetchButtons();
                const lost_controller = was_connected and !self.controller_connected;
                if (lost_controller and self.screen == .game) self.openMenu();
                if (buttons.select == 1 and buttons.start == 1) {
                    self.toggleMenu();
                    buttons = .{};
                }
                switch (self.screen) {
                    .menu => self.runMenuFrame(buttons),
                    .game => {
                        self.nes.controller1_hidden = self.waiting_for_release;
                        self.nes.runFrontendFrame();
                    },
                }
            }
        }

        /// Also tracks the connection of the controller. Returns no buttons during `waiting_for_release`.
        fn fetchButtons(self: *Self) Controller.Status {
            const status = self.frontend.fetchController1();
            self.controller_connected = status != null;
            const buttons = status orelse {
                self.waiting_for_release = true;
                return .{};
            };
            if (buttons == Controller.Status{}) self.waiting_for_release = false;
            return if (self.waiting_for_release) .{} else buttons;
        }

        fn toggleMenu(self: *Self) void {
            switch (self.screen) {
                .game => self.openMenu(),
                .menu => if (self.isGameLoaded()) self.resumeGame(),
            }
        }

        fn runMenuFrame(self: *Self, buttons: Controller.Status) void {
            if (self.frontend.drawNextFrame()) {
                self.menu.draw(self.frontend, self.controller_connected);
                self.frontend.presentFrame();
            }
            self.playSilentFrame();
            switch (self.menu.update(buttons)) {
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
                self.audio.buffer[self.audio_buffer_fill] = 0;
                self.audio_buffer_fill += 1;
                if (self.audio_buffer_fill == self.audio.buffer.len) {
                    self.audio.buffer = self.frontend.swapAudioBuffer(self.audio.buffer);
                    self.audio_buffer_fill = 0;
                }
            }
        }
    };
}

const font = @import("./font.zig");
const test_harness = @import("./test_harness.zig");
const buildRom = test_harness.buildRom;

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
    /// Null while no controller is connected.
    controller1: ?Controller.Status = .{},
    frames_left: usize = 0,
    picture: [240][256]u8 = undefined,
    audio_buffers: [2][256]i16 = undefined,
    filling_buffer_index: u1 = 0,
    handed_over_samples: usize = 0,
    /// The first samples handed over.
    samples: [16 * 1024]i16 = undefined,

    pub fn beginScanline(self: *TestFrontend, y: u8) *[256]u8 {
        return &self.picture[y];
    }

    pub fn endScanline(_: *TestFrontend, _: u8) void {}

    pub fn swapAudioBuffer(self: *TestFrontend, filled: []i16) []i16 {
        std.debug.assert(filled.ptr == &self.audio_buffers[self.filling_buffer_index]);
        const kept = self.samples[@min(self.handed_over_samples, self.samples.len)..];
        const kept_count = @min(kept.len, filled.len);
        @memcpy(kept[0..kept_count], filled[0..kept_count]);
        self.handed_over_samples += filled.len;
        self.filling_buffer_index +%= 1;
        return &self.audio_buffers[self.filling_buffer_index];
    }

    pub fn fetchController1(self: *TestFrontend) ?Controller.Status {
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
            .buffer = &self.frontend.audio_buffers[0],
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

    fn hold(self: *TestSystem, buttons: ?Controller.Status, frames: usize) void {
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

const select_start: Controller.Status = .{ .select = 1, .start = 1 };

/// Sets $00 to 1 once button A reads as down, and increments $01 on every read.
const record_a_presses = [_]u8{
    0xA9, 0x01, 0x8D, 0x16, 0x40, // $C100: LDA #1; STA $4016
    0xAD, 0x16, 0x40, 0x29, 0x01, // LDA $4016; AND #1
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
        system.press(select_start);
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

test "Select+Start freezes the game, plays silence and resumes the game exactly where it was" {
    try expectExactResumeAfter(select_start);
}

test "losing the controller freezes the game, plays silence and lets Select+Start resume it exactly where it was" {
    try expectExactResumeAfter(null);
}

/// `interruption` is the controller input that opens the menu.
fn expectExactResumeAfter(interruption: ?Controller.Status) !void {
    const rom = buildRom(0, 1, &test_harness.vblank_paced_tone);
    const files = [_]TestFrontend.File{.{ .name = "tone.nes", .contents = &rom }};
    var uninterrupted: TestSystem = undefined;
    uninterrupted.openMenu(&files);
    defer uninterrupted.deinit();
    var paused: TestSystem = undefined;
    paused.openMenu(&files);
    defer paused.deinit();
    for ([_]*TestSystem{ &uninterrupted, &paused }) |system| {
        system.press(.{ .a = 1 });
        system.hold(.{}, 4);
    }
    const nes = &paused.main_loop.nes;
    const samples_before_pause = paused.frontend.handed_over_samples + nes.apu.audio_buffer_fill;
    const cycles_before_pause = nes.total_cpu_cycles;

    paused.hold(interruption, 2);
    try std.testing.expectEqual(.menu, paused.main_loop.screen);
    paused.hold(.{}, 3);
    try std.testing.expectEqual(cycles_before_pause, nes.total_cpu_cycles);
    const silent_samples = 5 * 44_100 / menu_frames_per_second;

    paused.hold(select_start, 1);
    paused.hold(.{}, 7);
    uninterrupted.hold(.{}, 8);

    const reference = &uninterrupted.main_loop.nes;
    try std.testing.expectEqual(reference.total_cpu_cycles, nes.total_cpu_cycles);
    try std.testing.expectEqualSlices(u8, &reference.internal_ram, &nes.internal_ram);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&uninterrupted.frontend.picture), std.mem.asBytes(&paused.frontend.picture));
    const expected = uninterrupted.frontend.samples[0..uninterrupted.frontend.handed_over_samples];
    const actual = paused.frontend.samples[0..paused.frontend.handed_over_samples];
    const resumed_at = samples_before_pause + silent_samples;
    try std.testing.expect(std.mem.max(i16, expected[0..samples_before_pause]) > 0);
    try std.testing.expectEqualSlices(i16, expected[0..samples_before_pause], actual[0..samples_before_pause]);
    try std.testing.expect(std.mem.allEqual(i16, actual[samples_before_pause..resumed_at], 0));
    const compared = @min(expected.len - samples_before_pause, actual.len - resumed_at);
    // Eight frames were run after the pause. The last buffer of each system may not be handed over yet.
    try std.testing.expect(compared > 7 * 44_100 / menu_frames_per_second);
    try std.testing.expectEqualSlices(i16, expected[samples_before_pause..][0..compared], actual[resumed_at..][0..compared]);
}

test "losing the controller in the menu keeps the folder, the selection and the error" {
    const unsupported = buildRom(255, 1, &.{});
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{
        .{ .path = "games" },
        .{ .path = "games/a", .files = &.{ .{ .name = "1.nes" }, .{ .name = "2.nes", .contents = &unsupported } } },
    });
    defer system.deinit();
    system.press(.{ .a = 1 });
    system.press(.{ .down = 1 });

    const usual_hint = "A: start  B: up  L/R: page";
    const error_message = "Unsupported mapper";
    for ([_][]const u8{ usual_hint, error_message }) |bottom_line| {
        try system.expectLine(27, bottom_line);
        system.hold(null, 2);
        try system.expectLine(0, "a");
        try system.expectSelected(3, "2");
        try system.expectLine(27, "No controller connected");
        system.hold(.{}, 1);
        try system.expectSelected(3, "2");
        try system.expectLine(27, bottom_line);
        system.press(.{ .a = 1 });
    }
}

test "buttons held while the controller reconnects do nothing in the menu until all of them are released" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenu(&.{ .{ .name = "1.nes", .contents = &rom }, .{ .name = "2.nes" } });
    defer system.deinit();
    system.press(.{ .a = 1 });

    system.hold(null, 1);
    try std.testing.expectEqual(.menu, system.main_loop.screen);
    try system.expectLine(27, "No controller connected");
    system.hold(select_start, 2);
    try std.testing.expectEqual(.menu, system.main_loop.screen);
    system.hold(.{}, 1);
    system.hold(null, 1);
    system.hold(.{ .down = 1 }, 2);
    system.hold(.{}, 1);
    try system.expectSelected(2, "1");

    system.press(select_start);
    try std.testing.expectEqual(.game, system.main_loop.screen);
}

test "a game started without a controller runs, accepts input once one connects and opens the menu when it is lost" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.init(&.{.{ .path = "games", .files = &.{.{ .name = "a.nes", .contents = &rom }} }});
    defer system.deinit();
    try system.main_loop.startGame("games/a.nes");

    const ram = &system.main_loop.nes.internal_ram;
    system.hold(null, 3);
    try std.testing.expectEqual(.game, system.main_loop.screen);
    try std.testing.expect(ram[1] > 0);

    system.hold(.{ .a = 1 }, 2);
    try std.testing.expectEqual(0, ram[0]);
    system.hold(.{}, 1);
    system.hold(.{ .a = 1 }, 1);
    try std.testing.expectEqual(1, ram[0]);

    system.hold(null, 1);
    try std.testing.expectEqual(.menu, system.main_loop.screen);
}

test "the menu and the resumed game receive no buttons until all of them are released" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenu(&.{ .{ .name = "1.nes", .contents = &rom }, .{ .name = "2.nes" } });
    defer system.deinit();
    system.press(.{ .a = 1 });

    system.hold(select_start, 1);
    system.hold(.{ .select = 1, .down = 1 }, 1);
    system.hold(select_start, 1);
    try std.testing.expectEqual(.menu, system.main_loop.screen);
    system.hold(.{}, 1);
    try system.expectSelected(2, "1");

    const ram = &system.main_loop.nes.internal_ram;
    ram[1] = 0;
    system.hold(select_start, 1);
    system.hold(.{ .select = 1, .a = 1 }, 1);
    system.hold(select_start, 1);
    try std.testing.expectEqual(.game, system.main_loop.screen);
    try std.testing.expect(ram[1] > 0);
    try std.testing.expectEqual(0, ram[0]);

    system.hold(.{}, 1);
    system.hold(.{ .a = 1 }, 1);
    try std.testing.expectEqual(1, ram[0]);
}

test "Select+Start opens the menu in the starting folder and resumes from any folder" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{
        .{ .path = "games" },
        .{ .path = "games/a" },
        .{ .path = "games/b", .files = &.{.{ .name = "mario.nes", .contents = &rom }} },
    });
    defer system.deinit();
    system.press(select_start);
    try std.testing.expectEqual(.menu, system.main_loop.screen);
    system.press(.{ .down = 1 });
    try system.expectLine(27, "A: open  L/R: page");
    system.press(.{ .a = 1 });
    system.press(.{ .a = 1 });

    system.press(select_start);
    try system.expectLine(0, "My games");
    try system.expectSelected(2, "a/");
    try system.expectLine(27, "A:open Sel+Start:resume");
    system.press(.{ .b = 1 });
    try std.testing.expectEqual(.menu, system.main_loop.screen);
    system.press(.{ .down = 1 });
    system.press(.{ .a = 1 });
    try system.expectLine(0, "b");
    try system.expectLine(27, "A:start B:up Sel+Start:resume");
    system.press(select_start);
    try std.testing.expectEqual(.game, system.main_loop.screen);
}

test "choosing a game again starts it with cleared RAM" {
    const rom = buildRom(4, 1, &.{
        0xAD, 0x00, 0x60, 0x85, 0x00, // LDA $6000; STA $00
        0xE6, 0x01, // INC $01
        0xA9, 0x5A, 0x8D, 0x00, 0x60, // LDA #$5A; STA $6000
        0x4C, 0x0C, 0xC1, // JMP *
    });
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();
    system.press(.{ .a = 1 });
    const memory = &system.main_loop.cartridge_memory;
    try std.testing.expectEqual(0x5A, memory.prg_ram[0]);
    memory.chr_ram[0] = 0x5A;
    memory.vram[0] = 0x5A;

    system.press(select_start);
    system.press(.{ .a = 1 });

    try std.testing.expectEqualSlices(u8, &.{ 0, 1 }, system.main_loop.nes.internal_ram[0..2]);
    try std.testing.expectEqual(0, memory.chr_ram[0]);
    try std.testing.expectEqual(0, memory.vram[0]);
}

test "after a failed load the current game resumes, and another game can replace it" {
    const current = buildRom(4, 1, &.{
        0xA9, 0x5A, 0x8D, 0x00, 0x60, // LDA #$5A; STA $6000
        0xE6, 0x01, // $C105: INC $01
        0xAD, 0x00, 0x60, 0x85, 0x00, // LDA $6000; STA $00
        0x4C, 0x05, 0xC1, // JMP $C105
    });
    const unsupported = buildRom(255, 1, &.{});
    const other = buildRom(0, 1, &.{
        0xA9, 0x77, 0x85, 0x02, // LDA #$77; STA $02
        0x4C, 0x04, 0xC1, // JMP *
    });
    var system: TestSystem = undefined;
    system.openMenu(&.{
        .{ .name = "1.nes", .contents = &current },
        .{ .name = "2.nes", .contents = &unsupported },
        .{ .name = "3.nes", .contents = &other },
    });
    defer system.deinit();
    system.press(.{ .a = 1 });

    system.press(select_start);
    system.press(.{ .down = 1 });
    system.press(.{ .a = 1 });
    try system.expectLine(27, "Unsupported mapper");
    const ram = &system.main_loop.nes.internal_ram;
    ram[0..2].* = .{ 0, 0 };
    system.press(select_start);
    try std.testing.expect(ram[1] > 0);
    try std.testing.expectEqual(0x5A, ram[0]);

    system.press(select_start);
    for (0..2) |_| system.press(.{ .down = 1 });
    system.press(.{ .a = 1 });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0x77 }, ram[0..3]);
}
