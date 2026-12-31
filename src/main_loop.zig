//! The main loop of frontends that can access files. It switches between the menu and the game.
const std = @import("std");
const AudioOutput = @import("./audio_output.zig").AudioOutput;
const ButtonGestures = @import("./button_gestures.zig");
const Cartridge = @import("./cartridge.zig").Cartridge;
const Controller = @import("./controller.zig");
const frontend_contract = @import("./frontend.zig");
const FolderListing = frontend_contract.FolderListing;
const LoopControl = frontend_contract.LoopControl;
const Menu = @import("./menu.zig");
const Nes = @import("./nes.zig").Nes;
const SaveBrowser = @import("./save_browser.zig");
const SaveFolder = @import("./save_folder.zig");
const save_file = @import("./save_file.zig");
const screenshot_view = @import("./screenshot_view.zig");

const menu_frames_per_second = 60;

pub fn MainLoop(comptime Frontend: type) type {
    comptime frontend_contract.assertAccessesFiles(Frontend);
    return struct {
        const Self = @This();
        const Screen = union(enum) { game_list, save_browser: SaveBrowser, game };

        frontend: *Frontend,
        allocator: std.mem.Allocator,
        /// Written by the menu and by the game, which keeps a pointer to it.
        audio: AudioOutput(Frontend),
        screen: Screen = .game_list,
        /// The game list. It keeps its folder and selection while the save browser is open.
        menu: Menu,
        gestures: ButtonGestures = .{},
        /// Owned by `allocator`. The cartridge of `nes` points into it. Empty until a game is loaded.
        rom: []const u8 = &.{},
        /// Owned by `allocator`. The path of the file that `rom` was read from.
        rom_path: []const u8 = &.{},
        cartridge_memory: Cartridge.Memory = .{},
        nes: Nes(Frontend) = undefined,

        /// Initializes in place because the game keeps pointers into `self`. `allocator` holds the file
        /// names and the ROM, or two ROMs while a game replaces another or while the saves of a game are opened. It also
        /// holds the displayed save, or a save and its screenshot while they are written. Call `openMenu`, `openMenuAt` or `startGame` before `run`.
        pub fn init(self: *Self, frontend: *Frontend, allocator: std.mem.Allocator, folder: Menu.Folder, audio: AudioOutput(Frontend)) void {
            self.* = .{
                .frontend = frontend,
                .allocator = allocator,
                .audio = audio,
                .menu = .init(allocator, folder),
            };
        }

        pub fn deinit(self: *Self) void {
            self.closeScreen();
            self.menu.deinit();
            self.allocator.free(self.rom);
            self.allocator.free(self.rom_path);
        }

        /// A running game is frozen and highlighted in the menu.
        pub fn openMenu(self: *Self) void {
            self.menu.open(self.frontend, .{
                .highlighted_game_path = if (self.isGameLoaded()) self.rom_path else null,
                .is_game_loaded = self.isGameLoaded(),
            });
            self.switchTo(.game_list);
        }

        /// Highlights a game that is not running, for example the last one that `Frontend.gameLoaded` received before a
        /// restart. Call it before `run` instead of `openMenu`.
        pub fn openMenuAt(self: *Self, game_path: []const u8) void {
            std.debug.assert(!self.isGameLoaded());
            self.menu.open(self.frontend, .{ .highlighted_game_path = game_path, .is_game_loaded = false });
            self.switchTo(.game_list);
        }

        fn switchTo(self: *Self, screen: Screen) void {
            self.closeScreen();
            self.screen = screen;
            self.gestures.waitForRelease();
        }

        fn closeScreen(self: *Self) void {
            switch (self.screen) {
                .save_browser => |*browser| browser.deinit(),
                .game_list, .game => {},
            }
        }

        fn isGameLoaded(self: *const Self) bool {
            return self.rom.len > 0;
        }

        /// Starts the game from a cold start while the menu is open or before `run`. It receives no buttons until all of them are
        /// released. On failure, the current game stays loaded.
        pub fn startGame(self: *Self, path: []const u8) !void {
            try self.replaceGame(path, null);
        }

        /// Continues the game from `save`, or starts it from a cold start without one. On success, this closes the save
        /// browser, which can own `path` and `save`.
        fn replaceGame(self: *Self, path: []const u8, save: ?[]const u8) !void {
            std.debug.assert(self.screen != .game);
            const rom_path = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(rom_path);
            const rom = try self.frontend.readFile(path, self.allocator);
            errdefer self.allocator.free(rom);
            const cartridge = try Cartridge.load(rom, &self.cartridge_memory);
            if (save) |bytes| {
                try self.nes.initFromSave(self.frontend, cartridge, &self.audio, rom, bytes);
            } else {
                self.nes.init(self.frontend, cartridge, &self.audio);
            }

            self.allocator.free(self.rom);
            self.allocator.free(self.rom_path);
            self.rom = rom;
            self.rom_path = rom_path;
            self.switchTo(.game);
            if (@hasDecl(Frontend, "gameLoaded")) self.frontend.gameLoaded(rom_path);
        }

        /// Runs until the frontend stops it. `Frontend.swapAudioBuffer` paces both the menu and the game.
        pub fn run(self: *Self) void {
            while (self.frontend.pollInput() == .keep_running) {
                const input = self.gestures.update(self.frontend.fetchController1());
                if (input.has_lost_controller and self.screen == .game) self.openMenu();
                if (input.is_select_start_held) self.toggleMenu();
                switch (self.screen) {
                    .game_list => self.runMenuScreenFrame(&self.menu, input.released_shortcut),
                    .save_browser => |*browser| self.runMenuScreenFrame(browser, input.released_shortcut),
                    .game => self.nes.runFrontendFrame(input.held),
                }
            }
        }

        fn toggleMenu(self: *Self) void {
            switch (self.screen) {
                .game => self.openMenu(),
                .game_list, .save_browser => if (self.isGameLoaded()) self.switchTo(.game),
            }
        }

        /// `screen` points to the game list or to the save browser.
        fn runMenuScreenFrame(self: *Self, screen: anytype, released: ?ButtonGestures.ShortcutButton) void {
            const request = screen.update(self.frontend, &self.gestures, released);
            // The frame that saves the game takes the place of this one.
            if (request != .save_running_game) self.showMenuScreen(screen);
            self.carryOut(request, screen);
        }

        fn showMenuScreen(self: *Self, screen: anytype) void {
            if (self.frontend.drawNextFrame()) {
                screen.draw(self.frontend, self.gestures.is_controller_connected);
                self.frontend.presentFrame();
            }
            self.playSilentFrame();
        }

        /// `screen` made the request and shows the error if a game or its saves cannot be opened.
        fn carryOut(self: *Self, request: Menu.Request, screen: anytype) void {
            switch (request) {
                .none => {},
                .start_game => |game| self.replaceGame(game.path, game.save) catch |err| {
                    std.log.warn("cannot start '{s}' from {s}: {t}", .{ game.path, if (game.save == null) "its ROM" else "a save", err });
                    screen.showStartError(err);
                },
                .save_running_game => self.runSaveFrame(),
                .browse_saves => |path| self.openSaveBrowser(path) catch |err| {
                    std.log.warn("cannot browse the saves of '{s}': {t}", .{ path, err });
                    screen.showStartError(err);
                },
                .close_save_browser => self.switchTo(.game_list),
            }
        }

        fn openSaveBrowser(self: *Self, rom_path: []const u8) !void {
            const browser: SaveBrowser = try .init(self.frontend, self.allocator, rom_path, self.isGameLoaded());
            self.menu.clearMessage();
            self.switchTo(.{ .save_browser = browser });
        }

        /// Takes the place of a menu frame and shows the saved picture.
        fn runSaveFrame(self: *Self) void {
            const number = self.saveGame() catch |err| {
                std.log.warn("cannot save '{s}': {t}", .{ self.rom_path, err });
                return self.menu.showSaveError(err);
            };
            self.menu.showSaved(std.fs.path.stem(self.rom_path), number);
        }

        /// Advances the game by one frame and returns the number of the save.
        fn saveGame(self: *Self) !u32 {
            // Both buffers are too large for the stack of the ESP32.
            const screenshot = try self.allocator.create(save_file.Screenshot);
            defer self.allocator.destroy(screenshot);
            const save = try self.allocator.alloc(u8, Nes(Frontend).saveLen(self.nes.cartridge.mapper));
            defer self.allocator.free(save);
            try self.captureMutedFrame(screenshot);
            if (self.frontend.drawNextFrame()) {
                screenshot_view.draw(self.frontend, screenshot, &.{});
                self.frontend.presentFrame();
            }
            self.playSilentFrame();

            self.nes.save(self.rom, screenshot, save);
            const folder: SaveFolder = try .init(self.allocator, self.rom_path);
            defer folder.deinit();
            return folder.add(self.frontend, save);
        }

        fn captureMutedFrame(self: *Self, screenshot: *save_file.Screenshot) !void {
            // Twice the samples of a frame, so that the buffer never fills up and reaches the frontend.
            const discarded_samples = try self.allocator.alloc(i16, 2 * self.audio.sample_rate / menu_frames_per_second);
            defer self.allocator.free(discarded_samples);
            const audible = self.audio;
            defer self.audio = audible;
            self.audio = .init(self.frontend, audible.sample_rate, discarded_samples);
            self.nes.captureFrame(screenshot);
        }

        fn playSilentFrame(self: *Self) void {
            for (0..self.audio.sample_rate / menu_frames_per_second) |_| self.audio.write(0);
        }
    };
}

const font = @import("./font.zig");
const test_harness = @import("./test_harness.zig");
const buildRom = test_harness.buildRom;

const TestFrontend = TestFrontendShowing(.{});

/// Keeps the last drawn picture and serves files from memory.
fn TestFrontendShowing(comptime scanlines: frontend_contract.ScanlineRange) type {
    return struct {
        const Self = @This();
        pub const visible_scanline_range = scanlines;

        const black = 0x0F;
        const white = 0x30;
        const light_red = 0x26;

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

        const WrittenFile = struct {
            path: []const u8,
            contents: []u8,
        };

        palette: [64]u8 = std.simd.iota(u8, 64),
        /// Subfolders are the folders whose path is one level deeper.
        folders: []const Folder,
        /// Owned by `std.testing.allocator`.
        written_files: std.ArrayList(WrittenFile) = .empty,
        write_error: ?anyerror = null,
        delete_error: ?anyerror = null,
        /// Owned by `std.testing.allocator`.
        last_loaded_game: ?[]const u8 = null,
        /// Null while no controller is connected.
        controller1: ?Controller.Status = .{},
        frames_left: usize = 0,
        picture: [240][256]u8 = undefined,
        audio_buffers: [2][256]i16 = undefined,
        filling_buffer_index: u1 = 0,
        handed_over_samples: usize = 0,
        /// The first samples handed over.
        samples: [16 * 1024]i16 = undefined,

        fn deinit(self: *Self) void {
            for (self.written_files.items) |file| {
                std.testing.allocator.free(file.path);
                std.testing.allocator.free(file.contents);
            }
            self.written_files.deinit(std.testing.allocator);
            if (self.last_loaded_game) |path| std.testing.allocator.free(path);
        }

        pub fn beginScanline(self: *Self, y: u8) *[256]u8 {
            std.debug.assert(visible_scanline_range.contains(y));
            return &self.picture[y];
        }

        pub fn endScanline(_: *Self, _: u8) void {}

        pub fn swapAudioBuffer(self: *Self, filled: []i16) []i16 {
            std.debug.assert(filled.ptr == &self.audio_buffers[self.filling_buffer_index]);
            const kept = self.samples[@min(self.handed_over_samples, self.samples.len)..];
            const kept_count = @min(kept.len, filled.len);
            @memcpy(kept[0..kept_count], filled[0..kept_count]);
            self.handed_over_samples += filled.len;
            self.filling_buffer_index +%= 1;
            return &self.audio_buffers[self.filling_buffer_index];
        }

        pub fn fetchController1(self: *Self) ?Controller.Status {
            return self.controller1;
        }

        pub fn pollInput(self: *Self) LoopControl {
            if (self.frames_left == 0) return .stop;
            self.frames_left -= 1;
            return .keep_running;
        }

        pub fn drawNextFrame(_: *Self) bool {
            return true;
        }

        pub fn presentFrame(_: *Self) void {}

        pub fn listFolder(self: *Self, path: []const u8, listing: *FolderListing) anyerror!void {
            var is_found = false;
            for (self.written_files.items) |file| {
                if (!std.mem.eql(u8, std.fs.path.dirnamePosix(file.path).?, path)) continue;
                is_found = true;
                try listing.addFile(std.fs.path.basenamePosix(file.path));
            }
            if (self.folderAt(path)) |folder| {
                is_found = true;
                for (folder.files orelse return error.AccessDenied) |file| try listing.addFile(file.name);
            }
            if (!is_found) return error.FileNotFound;
            for (self.folders) |folder| {
                const parent = std.fs.path.dirnamePosix(folder.path) orelse continue;
                if (std.mem.eql(u8, parent, path)) try listing.addFolder(std.fs.path.basenamePosix(folder.path));
            }
        }

        pub fn readFile(self: *Self, path: []const u8, allocator: std.mem.Allocator) anyerror![]u8 {
            if (self.writtenFileIndex(path)) |index| return allocator.dupe(u8, self.written_files.items[index].contents);
            const file = try self.providedFile(path) orelse return error.FileNotFound;
            return allocator.dupe(u8, file.contents orelse return error.AccessDenied);
        }

        /// Succeeds in an unreadable folder, so that a test notices a save written after its folder could not be listed.
        pub fn writeFile(self: *Self, path: []const u8, contents: []const u8) anyerror!void {
            if (self.write_error) |err| return err;
            const provided_file = self.providedFile(path) catch null;
            if (provided_file != null or self.writtenFileIndex(path) != null) return error.PathAlreadyExists;
            const allocator = std.testing.allocator;
            const path_copy = try allocator.dupe(u8, path);
            errdefer allocator.free(path_copy);
            const contents_copy = try allocator.dupe(u8, contents);
            errdefer allocator.free(contents_copy);
            try self.written_files.append(allocator, .{ .path = path_copy, .contents = contents_copy });
        }

        pub fn gameLoaded(self: *Self, path: []const u8) void {
            if (self.last_loaded_game) |previous| std.testing.allocator.free(previous);
            self.last_loaded_game = std.testing.allocator.dupe(u8, path) catch unreachable;
        }

        /// Only finds written files.
        pub fn deleteFile(self: *Self, path: []const u8) anyerror!void {
            if (self.delete_error) |err| return err;
            const index = self.writtenFileIndex(path) orelse return error.FileNotFound;
            const file = self.written_files.orderedRemove(index);
            std.testing.allocator.free(file.path);
            std.testing.allocator.free(file.contents);
        }

        fn writtenFileIndex(self: *const Self, path: []const u8) ?usize {
            for (self.written_files.items, 0..) |file, index| if (std.mem.eql(u8, file.path, path)) return index;
            return null;
        }

        /// Fails if the folder is unreadable.
        fn providedFile(self: *Self, path: []const u8) error{AccessDenied}!?File {
            const folder = self.folderAt(std.fs.path.dirnamePosix(path).?) orelse return null;
            for (folder.files orelse return error.AccessDenied) |file| {
                if (std.mem.eql(u8, file.name, std.fs.path.basenamePosix(path))) return file;
            }
            return null;
        }

        fn folderAt(self: *Self, path: []const u8) ?Folder {
            for (self.folders) |folder| if (std.mem.eql(u8, folder.path, path)) return folder;
            return null;
        }
    };
}

const TestSystem = TestSystemWith(TestFrontend);

/// Drives a `MainLoop` through controller input and reads the text of the picture.
fn TestSystemWith(comptime SystemFrontend: type) type {
    return struct {
        const Self = @This();
        const Line = struct { text: []const u8, highlighted: bool };
        /// The save browser counts as the menu.
        const ShownScreen = enum { menu, game };

        frontend: SystemFrontend,
        main_loop: MainLoop(SystemFrontend),
        line_buffer: [30]u8,
        /// Used by `openMenu` only.
        starting_folder: [1]SystemFrontend.Folder,

        fn init(self: *Self, folders: []const SystemFrontend.Folder) void {
            std.testing.log_level = .err;
            self.frontend = .{ .folders = folders };
            self.initMainLoop();
        }

        fn initMainLoop(self: *Self) void {
            self.main_loop.init(&self.frontend, std.testing.allocator, .{ .path = "games", .name = "My games" }, .init(
                &self.frontend,
                44_100,
                &self.frontend.audio_buffers[0],
            ));
        }

        fn openMenu(self: *Self, files: ?[]const SystemFrontend.File) void {
            self.starting_folder = .{.{ .path = "games", .files = files }};
            self.openMenuWithFolders(&self.starting_folder);
        }

        /// The menu starts in the folder `games`.
        fn openMenuWithFolders(self: *Self, folders: []const SystemFrontend.Folder) void {
            self.init(folders);
            self.main_loop.openMenu();
            self.hold(.{}, 1);
        }

        fn deinit(self: *Self) void {
            self.main_loop.deinit();
            self.frontend.deinit();
        }

        /// Keeps the files.
        fn restart(self: *Self) void {
            self.restartWithoutMenu();
            self.main_loop.openMenu();
            self.hold(.{}, 1);
        }

        /// Keeps the files.
        fn restartAtLastLoadedGame(self: *Self) void {
            self.restartWithoutMenu();
            self.main_loop.openMenuAt(self.frontend.last_loaded_game.?);
            self.hold(.{}, 1);
        }

        fn restartWithoutMenu(self: *Self) void {
            self.main_loop.deinit();
            self.frontend.filling_buffer_index = 0;
            self.initMainLoop();
        }

        fn expectWrittenFiles(self: *const Self, paths: []const []const u8) !void {
            const files = self.frontend.written_files.items;
            try std.testing.expectEqual(paths.len, files.len);
            for (paths, files) |path, file| try std.testing.expectEqualStrings(path, file.path);
        }

        fn hold(self: *Self, buttons: ?Controller.Status, frames: usize) void {
            self.frontend.controller1 = buttons;
            self.frontend.frames_left = frames;
            self.main_loop.run();
        }

        fn press(self: *Self, buttons: Controller.Status) void {
            self.hold(buttons, 1);
            self.hold(.{}, 1);
        }

        fn shownScreen(self: *const Self) ShownScreen {
            return switch (self.main_loop.screen) {
                .game_list, .save_browser => .menu,
                .game => .game,
            };
        }

        /// Samples handed over to the frontend plus those in the buffer being filled.
        fn producedSampleCount(self: *const Self) usize {
            return self.frontend.handed_over_samples + self.main_loop.audio.pendingSamples().len;
        }

        fn line(self: *Self, index: usize) !Line {
            const top = 8 + index * 8;
            const highlighted = self.frontend.picture[top + 7][8 + 29 * 8 + 7] == SystemFrontend.white;
            const paper: u8 = if (highlighted) SystemFrontend.white else SystemFrontend.black;
            for (&self.line_buffer, 0..) |*char, column| {
                var glyph: font.Glyph = @splat(0);
                for (&glyph, 0..) |*bits, y| {
                    for (self.frontend.picture[top + y][8 + column * 8 ..][0..8], 0..) |pixel, x| {
                        if (pixel != paper) bits.* |= @as(u8, 1) << @intCast(x);
                    }
                }
                char.* = for (' '..'~' + 1) |candidate| {
                    if (std.mem.eql(u8, &glyph, &font.glyph(@intCast(candidate)))) break @intCast(candidate);
                } else return error.UnknownGlyph;
            }
            return .{ .text = std.mem.trimEnd(u8, &self.line_buffer, " "), .highlighted = highlighted };
        }

        fn expectLine(self: *Self, index: usize, text: []const u8) !void {
            try std.testing.expectEqualStrings(text, (try self.line(index)).text);
        }

        fn expectBrowser(self: *const Self, screenshot: ?*const save_file.Screenshot, position: []const u8, bottom_text: []const u8) !void {
            const shows_hints = std.mem.eql(u8, bottom_text, browser_hints) or std.mem.eql(u8, bottom_text, browser_hints_in_game);
            try self.expectOverlaidScreenshot(screenshot, &.{
                .{ .line = 0, .chars = position, .color = SystemFrontend.white },
                .{ .line = 0, .column = position.len, .chars = "  Sel:delete", .color = SystemFrontend.light_red },
                .{ .line = 27, .chars = bottom_text, .color = if (shows_hints) SystemFrontend.light_red else SystemFrontend.white },
            });
        }

        fn expectDeleteConfirmation(self: *const Self, screenshot: ?*const save_file.Screenshot, position: []const u8) !void {
            try self.expectOverlaidScreenshot(screenshot, &.{
                .{ .line = 0, .chars = position, .color = SystemFrontend.white },
                .{ .line = 27, .chars = "Delete this save?  A:yes B:no", .color = SystemFrontend.light_red },
            });
        }

        /// Expects the whole picture to be `screenshot`, or black without one, with only `texts` over it.
        fn expectOverlaidScreenshot(self: *const Self, screenshot: ?*const save_file.Screenshot, texts: []const screenshot_view.OverlaidText) !void {
            var expected: save_file.Screenshot = if (screenshot) |pixels| pixels.* else @splat(@splat(SystemFrontend.black));
            for (texts) |text| {
                for (text.chars, text.column..) |char, column| for (font.glyph(char), 0..) |bits, y| for (0..8) |x| {
                    const is_ink = bits >> @intCast(x) & 1 == 1;
                    expected[8 + text.line * 8 + y][8 + column * 8 + x] = if (is_ink) text.color else SystemFrontend.black;
                };
            }
            for (&expected, &self.frontend.picture) |*row, *drawn| try std.testing.expectEqualSlices(u8, row, drawn);
        }

        /// The last frame draws the browser, which opens when Start is released.
        fn openSaves(self: *Self) void {
            self.press(start);
            self.hold(.{}, 1);
        }

        /// The last frame draws the confirmation, which opens when Select is released.
        fn askForDeletion(self: *Self) void {
            self.press(select);
            self.hold(.{}, 1);
        }

        /// The last frame draws the next save, or the list after the last save.
        fn deleteDisplayedSave(self: *Self) void {
            self.askForDeletion();
            self.press(.{ .a = 1 });
        }

        fn expectSelected(self: *Self, index: usize, text: []const u8) !void {
            const selected = try self.line(index);
            try std.testing.expectEqualStrings(text, selected.text);
            try std.testing.expect(selected.highlighted);
        }
    };
}

const select_start: Controller.Status = .{ .select = 1, .start = 1 };

/// Sets $00 to 1 once button A reads as down, and increments $01 on every read.
const record_a_presses = [_]u8{
    0xA9, 0x01, 0x8D, 0x16, 0x40, // $C100: LDA #1; STA $4016
    0xAD, 0x16, 0x40, 0x29, 0x01, // LDA $4016; AND #1
    0x05, 0x00, 0x85, 0x00, // ORA $00; STA $00
    0xE6, 0x01, // INC $01
    0x4C, 0x00, 0xC1, // JMP $C100
};

test "the test frontend refuses to overwrite a file, like the frontend contract requires" {
    var frontend: TestFrontend = .{ .folders = &.{.{ .path = "games", .files = &.{
        .{ .name = "provided.sav", .contents = "first" },
        .{ .name = "unreadable.sav", .contents = null },
    } }} };
    defer frontend.deinit();
    try frontend.writeFile("games/written.sav", "first");

    for ([_][]const u8{ "games/written.sav", "games/provided.sav" }) |path| {
        try std.testing.expectError(error.PathAlreadyExists, frontend.writeFile(path, "second"));
        const contents = try frontend.readFile(path, std.testing.allocator);
        defer std.testing.allocator.free(contents);
        try std.testing.expectEqualStrings("first", contents);
    }
    try std.testing.expectError(error.PathAlreadyExists, frontend.writeFile("games/unreadable.sav", "second"));
}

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

test "Up and Down scroll by one entry, and Left and Right by a page of 23" {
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
    for (0..23) |_| system.press(.{ .down = 1 });
    try system.expectLine(2, "01");
    try system.expectSelected(24, "23");
    system.press(.{ .right = 1 });
    try system.expectLine(2, "24");
    try system.expectSelected(24, "46");
    system.press(.{ .right = 1 });
    try system.expectLine(2, "37");
    try system.expectSelected(24, "59");
    system.press(.{ .left = 1 });
    try system.expectLine(2, "14");
    try system.expectSelected(24, "36");
    for (0..23) |_| system.press(.{ .up = 1 });
    try system.expectSelected(2, "13");
    system.press(.{ .left = 1 });
    try system.expectSelected(2, "00");
}

test "a blank line separates a full list from the button hints, which have their own color" {
    var files: [40]TestFrontend.File = @splat(.{ .name = "W.nes" });
    var system: TestSystem = undefined;
    system.openMenu(&files);
    defer system.deinit();

    try system.expectLine(24, "W");
    try system.expectLine(25, "");
    for ([_]usize{ 26, 27 }) |hint_line| {
        const rows = system.frontend.picture[8 + hint_line * 8 ..][0..8];
        const pixels: []const u8 = std.mem.asBytes(rows);
        try std.testing.expect(std.mem.indexOfScalar(u8, pixels, TestFrontend.light_red) != null);
        try std.testing.expect(std.mem.indexOfScalar(u8, pixels, TestFrontend.white) == null);
    }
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

test "a game started from the menu writes after the silence already in the buffer" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();

    system.hold(.{ .a = 1 }, 1);

    try std.testing.expectEqual(.game, system.shownScreen());
    // The two menu frames do not end on a buffer boundary.
    try std.testing.expect(system.main_loop.audio.pendingSamples().len > 0);
    try std.testing.expectEqual(2 * 44_100 / menu_frames_per_second, system.producedSampleCount());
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
    try std.testing.expectEqual(.game, system.shownScreen());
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

    try std.testing.expectEqual(.game, system.shownScreen());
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
    const samples_before_pause = paused.producedSampleCount();
    const cycles_before_pause = nes.total_cpu_cycles;

    paused.hold(interruption, 2);
    try std.testing.expectEqual(.menu, paused.shownScreen());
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
    try std.testing.expectEqual(.menu, system.shownScreen());
    try system.expectLine(27, "No controller connected");
    system.hold(select_start, 2);
    try std.testing.expectEqual(.menu, system.shownScreen());
    system.hold(.{}, 1);
    system.hold(null, 1);
    system.hold(.{ .down = 1 }, 2);
    system.hold(.{}, 1);
    try system.expectSelected(2, "1");

    system.press(select_start);
    try std.testing.expectEqual(.game, system.shownScreen());
}

test "a game started without a controller runs, accepts input once one connects and opens the menu when it is lost" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.init(&.{.{ .path = "games", .files = &.{.{ .name = "a.nes", .contents = &rom }} }});
    defer system.deinit();
    try system.main_loop.startGame("games/a.nes");

    const ram = &system.main_loop.nes.internal_ram;
    system.hold(null, 3);
    try std.testing.expectEqual(.game, system.shownScreen());
    try std.testing.expect(ram[1] > 0);

    system.hold(.{ .a = 1 }, 2);
    try std.testing.expectEqual(0, ram[0]);
    system.hold(.{}, 1);
    system.hold(.{ .a = 1 }, 1);
    try std.testing.expectEqual(1, ram[0]);

    system.hold(null, 1);
    try std.testing.expectEqual(.menu, system.shownScreen());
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
    try std.testing.expectEqual(.menu, system.shownScreen());
    system.hold(.{}, 1);
    try system.expectSelected(2, "1");

    const ram = &system.main_loop.nes.internal_ram;
    ram[1] = 0;
    system.hold(select_start, 1);
    system.hold(.{ .select = 1, .a = 1 }, 1);
    system.hold(select_start, 1);
    try std.testing.expectEqual(.game, system.shownScreen());
    try std.testing.expect(ram[1] > 0);
    try std.testing.expectEqual(0, ram[0]);

    system.hold(.{}, 1);
    system.hold(.{ .a = 1 }, 1);
    try std.testing.expectEqual(1, ram[0]);
}

test "Select+Start highlights the running game in its folder, and resumes it from any folder" {
    const rom = buildRom(0, 1, &record_a_presses);
    var names: [30][6]u8 = undefined;
    var files: [30]TestFrontend.File = undefined;
    for (&names, &files, 0..) |*name, *file, i| {
        file.* = .{ .name = try std.fmt.bufPrint(name, "{d:0>2}.nes", .{i}), .contents = &rom };
    }
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{
        .{ .path = "games" },
        .{ .path = "games/a" },
        .{ .path = "games/b", .files = &files },
        .{ .path = "games/b/nested" },
    });
    defer system.deinit();
    system.press(select_start);
    try std.testing.expectEqual(.menu, system.shownScreen());
    system.press(.{ .down = 1 });
    try system.expectLine(27, "A: open  L/R: page");
    system.press(.{ .a = 1 });
    for (0..28) |_| system.press(.{ .down = 1 });
    system.press(.{ .a = 1 });

    system.press(select_start);
    try system.expectLine(0, "b");
    try system.expectSelected(24, "27");
    try system.expectLine(27, "A:start B:up Sel+Start:resume");
    system.press(.{ .b = 1 });
    try system.expectLine(0, "My games");
    try system.expectSelected(2, "a/");
    try system.expectLine(27, "A:open Sel+Start:resume");
    system.press(select_start);
    try std.testing.expectEqual(.game, system.shownScreen());
    system.press(select_start);
    try system.expectSelected(24, "27");
}

test "after a restart, the menu can highlight the last game that was loaded, from its ROM or from a save" {
    const rom = buildRom(0, 1, &record_a_presses);
    const unsupported = buildRom(255, 1, &.{});
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{
        .{ .path = "games" },
        .{ .path = "games/a", .files = &.{
            .{ .name = "1.nes", .contents = &rom },
            .{ .name = "2.nes", .contents = &rom },
            .{ .name = "3.nes", .contents = &unsupported },
        } },
    });
    defer system.deinit();
    system.press(.{ .a = 1 });
    system.press(.{ .down = 1 });
    system.press(.{ .a = 1 });
    system.press(select_start);
    system.press(select);
    system.press(.{ .down = 1 });
    system.press(.{ .a = 1 });
    try system.expectLine(27, "Unsupported mapper");

    system.restartAtLastLoadedGame();
    try system.expectLine(0, "a");
    try system.expectSelected(3, "2");
    try system.expectLine(26, "Start:saves");
    try system.expectLine(27, "A: start  B: up  L/R: page");

    system.press(.{ .up = 1 });
    system.press(.{ .a = 1 });
    system.press(select_start);
    system.press(.{ .down = 1 });
    system.openSaves();
    system.press(.{ .a = 1 });
    system.restartAtLastLoadedGame();
    try system.expectSelected(3, "2");
}

test "the menu opens in the starting folder if the folder of the last loaded game cannot be read" {
    var system: TestSystem = undefined;
    system.init(&.{ .{ .path = "games", .files = &.{.{ .name = "a.nes" }} }, .{ .path = "games/unreadable", .files = null } });
    defer system.deinit();

    for ([_][]const u8{ "games/missing/a.nes", "games/unreadable/a.nes" }) |path| {
        system.main_loop.openMenuAt(path);
        system.hold(.{}, 1);
        try system.expectLine(0, "My games");
        try system.expectSelected(2, "unreadable/");
    }
}

test "the menu opens in the starting folder if the running game is outside it" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.init(&.{
        .{ .path = "games", .files = &.{ .{ .name = "a.nes" }, .{ .name = "mario.nes" } } },
        .{ .path = "games 2", .files = &.{.{ .name = "mario.nes", .contents = &rom }} },
    });
    defer system.deinit();
    try system.main_loop.startGame("games 2/mario.nes");
    system.hold(.{}, 1);

    system.press(select_start);

    try system.expectLine(0, "My games");
    try system.expectSelected(2, "a");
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

test "folders whose name starts with a dot are not listed" {
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{ .{ .path = "games" }, .{ .path = "games/.save" }, .{ .path = "games/a.b" } });
    defer system.deinit();

    try system.expectSelected(2, "a.b/");
    try system.expectLine(3, "");
}

const select: Controller.Status = .{ .select = 1 };
const start: Controller.Status = .{ .start = 1 };

/// Plays a tone and changes the backdrop color several times per scanline, so that every frame has a different picture.
const tone_and_colors = [_]u8{
    0xA9, 0x01, 0x8D, 0x15, 0x40, // LDA #$01; STA $4015
    0xA9, 0xBF, 0x8D, 0x00, 0x40, // LDA #$BF; STA $4000
    0xA9, 0xFD, 0x8D, 0x02, 0x40, // LDA #$FD; STA $4002
    0xA9, 0x08, 0x8D, 0x03, 0x40, // LDA #$08; STA $4003
    0xA9, 0x3F, 0x8D, 0x06, 0x20, // $C114: LDA #$3F; STA $2006
    0xA9, 0x00, 0x8D, 0x06, 0x20, // LDA #$00; STA $2006
    0xE6, 0x00, 0xA5, 0x00, 0x8D, 0x07, 0x20, // INC $00; LDA $00; STA $2007
    0xD0, 0xED, // BNE $C114
    0xE6, 0x01, // INC $01
    0x4C, 0x14, 0xC1, // JMP $C114
};

test "Select saves the running game, whatever is highlighted, and its newest save loads after a restart" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenu(&.{ .{ .name = "Castlevania.nes", .contents = &rom }, .{ .name = "other.nes" } });
    defer system.deinit();
    const ram = &system.main_loop.nes.internal_ram;
    system.press(.{ .a = 1 });
    system.press(select_start);
    system.press(select);
    system.press(select_start);
    system.press(.{ .a = 1 });
    system.press(select_start);
    system.press(.{ .down = 1 });

    system.press(select);
    try std.testing.expectEqual(.menu, system.shownScreen());
    system.hold(.{}, 1);
    try system.expectLine(27, "Saved Castlevania #2");
    try system.expectSelected(3, "other");
    try system.expectWrittenFiles(&.{ "games/.save/Castlevania/1.sav", "games/.save/Castlevania/2.sav" });
    const reads_at_save = ram[1];
    system.press(.{ .up = 1 });
    try system.expectLine(27, "A:start Sel+Start:resume");

    system.restart();
    system.openSaves();
    system.hold(.{ .a = 1 }, 1);
    try std.testing.expectEqual(.game, system.shownScreen());
    try std.testing.expectEqualSlices(u8, &.{ 1, reads_at_save }, ram[0..2]);
}

test "a game loaded from a save receives no buttons until all of them are released" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();
    system.press(.{ .a = 1 });
    system.press(select_start);
    system.press(select);

    system.openSaves();
    system.hold(.{ .a = 1 }, 3);
    try std.testing.expectEqual(.game, system.shownScreen());
    const ram = &system.main_loop.nes.internal_ram;
    try std.testing.expectEqual(0, ram[0]);
    system.hold(.{}, 1);
    system.hold(.{ .a = 1 }, 1);
    try std.testing.expectEqual(1, ram[0]);
}

test "a save loads while another game is running, and saving afterwards numbers the saves of the loaded game" {
    const first = buildRom(0, 1, &.{ 0xA9, 0x11, 0x85, 0x02, 0x4C, 0x04, 0xC1 }); // LDA #$11; STA $02; JMP *
    const second = buildRom(4, 1, &.{ 0xA9, 0x22, 0x85, 0x02, 0x4C, 0x04, 0xC1 }); // LDA #$22; STA $02; JMP *
    var system: TestSystem = undefined;
    system.openMenu(&.{ .{ .name = "1.nes", .contents = &first }, .{ .name = "2.nes", .contents = &second } });
    defer system.deinit();
    system.press(.{ .a = 1 });
    system.press(select_start);
    system.press(select);
    system.press(.{ .down = 1 });
    system.press(.{ .a = 1 });
    const ram = &system.main_loop.nes.internal_ram;
    try std.testing.expectEqual(0x22, ram[2]);

    system.press(select_start);
    system.press(.{ .up = 1 });
    system.openSaves();
    system.press(start);
    try std.testing.expectEqual(.game, system.shownScreen());
    try std.testing.expectEqual(0x11, ram[2]);

    system.hold(.{}, 1);
    system.press(select_start);
    system.press(select);
    try system.expectWrittenFiles(&.{ "games/.save/1/1.sav", "games/.save/1/2.sav" });
}

test "Start shows a message for a game without saves and does nothing on a folder, and Select does nothing without a running game" {
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{ .{ .path = "games", .files = &.{.{ .name = "a.nes" }} }, .{ .path = "games/folder" } });
    defer system.deinit();

    system.press(start);
    system.press(select);
    system.hold(.{}, 1);
    try system.expectSelected(2, "folder/");
    try system.expectLine(27, "A: open  L/R: page");
    system.press(.{ .down = 1 });
    system.press(start);
    system.hold(.{}, 1);
    try system.expectLine(27, "No saves for this game");
    try system.expectWrittenFiles(&.{});
}

test "the save hints depend on the running game and on the highlighted entry" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{ .{ .path = "games", .files = &.{.{ .name = "a.nes", .contents = &rom }} }, .{ .path = "games/folder" } });
    defer system.deinit();

    try system.expectLine(26, "");
    system.press(.{ .down = 1 });
    try system.expectLine(26, "Start:saves");
    system.press(.{ .a = 1 });
    system.press(select_start);
    try system.expectLine(26, "Sel:save  Start:saves");
    system.press(.{ .up = 1 });
    try system.expectLine(26, "Sel:save");
}

test "Select+Start never saves or loads, whichever button is pressed or released first" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();
    // Without a running game, Select+Start leaves the menu open.
    for ([_]Controller.Status{ select, start }) |first| {
        for ([_]Controller.Status{ select, start }) |last| {
            for ([_]Controller.Status{ first, select_start, last, .{} }) |buttons| system.hold(buttons, 1);
            system.hold(.{}, 1);
            try system.expectLine(27, "A: start  L/R: page");
        }
    }

    system.press(.{ .a = 1 });
    for ([_]Controller.Status{ select, start }) |first| {
        for ([_]Controller.Status{ select, start }) |last| {
            for ([_]TestSystem.ShownScreen{ .menu, .game }) |screen| {
                for ([_]Controller.Status{ first, select_start, last, .{} }) |buttons| system.hold(buttons, 1);
                try std.testing.expectEqual(screen, system.shownScreen());
            }
        }
    }
    try system.expectWrittenFiles(&.{});
}

test "losing the controller while Select is held does not save" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();
    system.press(.{ .a = 1 });
    system.press(select_start);

    system.hold(select, 1);
    system.hold(null, 1);
    system.hold(.{}, 2);

    try system.expectWrittenFiles(&.{});
}

test "a save shows and stores the frame it runs, without sound, and the game resumes after it" {
    const rom = buildRom(0, 1, &tone_and_colors);
    const files = [_]TestFrontend.File{.{ .name = "a.nes", .contents = &rom }};
    var reference: TestSystem = undefined;
    reference.openMenu(&files);
    defer reference.deinit();
    var system: TestSystem = undefined;
    system.openMenu(&files);
    defer system.deinit();
    for ([_]*TestSystem{ &reference, &system }) |started| {
        started.press(.{ .a = 1 });
        started.hold(.{}, 4);
    }
    const samples_before_pause = system.producedSampleCount();
    const heard = system.frontend.samples[0..samples_before_pause];
    try std.testing.expect(std.mem.max(i16, heard[0..system.frontend.handed_over_samples]) > 0);

    system.press(select_start);
    system.hold(select, 1);
    system.hold(.{}, 1);

    reference.hold(.{}, 1);
    const picture = std.mem.asBytes(&reference.frontend.picture);
    try std.testing.expect(!std.mem.eql(u8, picture[0..256], picture[239 * 256 ..]));
    const save = system.frontend.written_files.items[0].contents;
    try std.testing.expectEqualSlices(u8, picture, std.mem.asBytes(try save_file.readScreenshot(save)));
    try std.testing.expectEqualSlices(u8, picture, std.mem.asBytes(&system.frontend.picture));
    system.hold(.{}, 3);
    const silent_samples = 7 * (44_100 / menu_frames_per_second);
    try std.testing.expectEqual(samples_before_pause + silent_samples, system.producedSampleCount());
    const menu_samples = system.frontend.samples[samples_before_pause..system.frontend.handed_over_samples];
    try std.testing.expect(std.mem.allEqual(i16, menu_samples, 0));
    try std.testing.expect(std.mem.allEqual(i16, system.main_loop.audio.pendingSamples(), 0));

    system.press(select_start);
    reference.hold(.{}, 2);
    try std.testing.expectEqual(reference.main_loop.nes.total_cpu_cycles, system.main_loop.nes.total_cpu_cycles);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&reference.frontend.picture), std.mem.asBytes(&system.frontend.picture));
}

test "a frontend that hides scanlines writes the same save as one that shows all" {
    const rom = buildRom(0, 1, &tone_and_colors);
    const CroppedFrontend = TestFrontendShowing(.{ .first = 24, .last = 200 });
    var full: TestSystem = undefined;
    full.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer full.deinit();
    var cropped: TestSystemWith(CroppedFrontend) = undefined;
    cropped.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer cropped.deinit();

    inline for (.{ &full, &cropped }) |system| {
        for ([_]Controller.Status{ .{ .a = 1 }, select_start, select }) |buttons| system.press(buttons);
    }

    try std.testing.expectEqualSlices(u8, full.frontend.written_files.items[0].contents, cropped.frontend.written_files.items[0].contents);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(full.frontend.picture[24..201]), std.mem.asBytes(cropped.frontend.picture[24..201]));
}

test "a failed write shows an error, and the game resumes" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();
    system.press(.{ .a = 1 });
    system.press(select_start);

    for ([_]struct { anyerror, []const u8 }{
        .{ error.AccessDenied, "Cannot save" },
        .{ error.SdCardFull, "SD card full" },
    }) |case| {
        system.frontend.write_error, const message = case;
        system.press(select);
        system.hold(.{}, 1);
        try system.expectLine(27, message);
    }
    try system.expectWrittenFiles(&.{});

    const cycles_before_resume = system.main_loop.nes.total_cpu_cycles;
    system.press(select_start);
    try std.testing.expectEqual(.game, system.shownScreen());
    try std.testing.expect(system.main_loop.nes.total_cpu_cycles > cycles_before_resume);
}

/// Starts the first game of the menu and saves it `count` times, with a frame of the game before each save.
fn saveTimes(system: *TestSystem, count: usize) void {
    system.press(.{ .a = 1 });
    for (0..count) |_| {
        system.press(select_start);
        system.press(select);
        system.press(select_start);
    }
    system.press(select_start);
}

fn screenshotOf(save: []const u8) *const save_file.Screenshot {
    return save_file.readScreenshot(save) catch unreachable;
}

const browser_hints = "A: load  B: back  U/D: browse";
const browser_hints_in_game = "A:load B:back Sel+Start:resume";

test "the save browser opens on the newest save, Up and Down stop at the ends, and Start loads the displayed save" {
    const rom = buildRom(0, 1, &tone_and_colors);
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();
    saveTimes(&system, 10);
    const files = system.frontend.written_files.items;
    const ram = &system.main_loop.nes.internal_ram;

    system.restart();
    system.hold(start, 1);
    try system.expectLine(0, "My games");
    system.hold(.{}, 2);
    const newest = screenshotOf(files[9].contents);
    try system.expectBrowser(newest, "1/10", browser_hints);
    system.press(.{ .up = 1 });
    try system.expectBrowser(newest, "1/10", browser_hints);
    system.press(.{ .down = 1 });
    try system.expectBrowser(screenshotOf(files[8].contents), "2/10", browser_hints);
    for (0..10) |_| system.press(.{ .down = 1 });
    try system.expectBrowser(screenshotOf(files[0].contents), "10/10", browser_hints);
    system.press(.{ .up = 1 });
    try system.expectBrowser(screenshotOf(files[1].contents), "9/10", browser_hints);

    system.hold(start, 1);
    try std.testing.expectEqual(.menu, system.shownScreen());
    system.hold(.{}, 1);
    try std.testing.expectEqual(.game, system.shownScreen());
    const saved_ram = files[1].contents[files[1].contents.len - @sizeOf(Cartridge.Memory) - ram.len ..][0..ram.len];
    try std.testing.expectEqualSlices(u8, saved_ram, ram);
}

test "B returns from the save browser to the same folder, highlighted game and scroll position" {
    var names: [40][6]u8 = undefined;
    var files: [40]TestFrontend.File = undefined;
    for (&names, &files, 0..) |*name, *file, i| {
        file.* = .{ .name = try std.fmt.bufPrint(name, "{d:0>2}.nes", .{i}) };
    }
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{
        .{ .path = "games" },
        .{ .path = "games/a", .files = &files },
        .{ .path = "games/a/.save/28", .files = &.{.{ .name = "1.sav" }} },
    });
    defer system.deinit();
    system.press(.{ .a = 1 });
    for (0..30) |_| system.press(.{ .down = 1 });
    for (0..2) |_| system.press(.{ .up = 1 });
    system.openSaves();
    try system.expectBrowser(null, "1/1", "Damaged save");

    system.hold(.{ .b = 1 }, 3);
    system.hold(.{}, 1);

    try system.expectLine(0, "a");
    try system.expectLine(2, "08");
    try system.expectSelected(22, "28");
    try system.expectLine(27, "A: start  B: up  L/R: page");
}

test "each kind of unusable save shows its error and cannot be loaded, and the others can be browsed" {
    // The saves of the two mappers have different lengths.
    const rom = buildRom(4, 1, &tone_and_colors);
    const other = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{
        .{ .path = "games", .files = &.{ .{ .name = "1.nes", .contents = &rom }, .{ .name = "2.nes", .contents = &other } } },
        .{ .path = "games/.save/2", .files = &.{ .{ .name = "2.sav", .contents = null }, .{ .name = "3.sav", .contents = "NESTSAVE" } } },
    });
    defer system.deinit();
    saveTimes(&system, 1);
    const save = system.frontend.written_files.items[0].contents;
    system.press(.{ .down = 1 });
    system.press(.{ .a = 1 });
    system.press(select_start);
    system.press(select);
    const usable = system.frontend.written_files.items[1].contents;
    const version_offset = 8;
    save[version_offset] ^= 0x10;
    try system.frontend.writeFile("games/.save/2/5.sav", save);
    save[version_offset] ^= 0x10;
    try system.frontend.writeFile("games/.save/2/6.sav", save);
    save[save.len - 1] ^= 0x10;
    try system.frontend.writeFile("games/.save/2/7.sav", save);
    const longer = try std.mem.concat(std.testing.allocator, u8, &.{ usable, "0" });
    defer std.testing.allocator.free(longer);
    save_file.seal(longer, &other, screenshotOf(usable));
    try system.frontend.writeFile("games/.save/2/8.sav", longer);
    const cycles = system.main_loop.nes.total_cpu_cycles;
    system.press(.{ .down = 1 });
    system.openSaves();

    const screenshot = screenshotOf(save);
    for ([_]struct { ?*const save_file.Screenshot, []const u8, []const u8 }{
        .{ screenshotOf(longer), "1/7", "Damaged save" },
        .{ screenshot, "2/7", "Damaged save" },
        .{ screenshot, "3/7", "Save of another game" },
        .{ screenshot, "4/7", "Save of another version" },
        .{ screenshotOf(usable), "5/7", browser_hints_in_game },
        .{ null, "6/7", "Damaged save" },
        .{ null, "7/7", "Cannot read file" },
    }) |case| {
        const picture, const position, const bottom_text = case;
        if (picture != screenshotOf(usable)) for ([_]Controller.Status{ .{ .a = 1 }, start }) |buttons| {
            system.press(buttons);
            system.hold(.{}, 1);
        };
        try system.expectBrowser(picture, position, bottom_text);
        system.press(.{ .down = 1 });
    }

    try std.testing.expectEqual(cycles, system.main_loop.nes.total_cpu_cycles);
    for (0..2) |_| system.press(.{ .up = 1 });
    system.press(.{ .a = 1 });
    try std.testing.expectEqual(.game, system.shownScreen());
}

test "Select+Start resumes the game from the save browser and its confirmation without loading or deleting, whichever button is pressed or released first" {
    const rom = buildRom(0, 1, &tone_and_colors);
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();
    saveTimes(&system, 1);
    const nes = &system.main_loop.nes;
    for ([_]Controller.Status{ select, start }) |first| {
        for ([_]Controller.Status{ select, start }) |last| {
            for ([_]bool{ false, true }) |is_confirming| {
                system.openSaves();
                if (is_confirming) system.askForDeletion();
                const cycles = nes.total_cpu_cycles;
                system.hold(first, 1);
                try std.testing.expectEqual(cycles, nes.total_cpu_cycles);
                for ([_]Controller.Status{ select_start, last, .{} }) |buttons| system.hold(buttons, 1);
                try std.testing.expectEqual(.game, system.shownScreen());
                try std.testing.expect(nes.total_cpu_cycles > cycles);
                system.press(select_start);
                try system.expectLine(0, "My games");
            }
        }
    }
    try system.expectWrittenFiles(&.{"games/.save/a/1.sav"});
}

test "without a running game, Select+Start does nothing in the save browser, even if Select is released last" {
    const rom = buildRom(0, 1, &tone_and_colors);
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();
    saveTimes(&system, 1);
    system.restart();
    system.openSaves();

    for ([_]Controller.Status{ select, select_start, select, .{}, .{} }) |buttons| system.hold(buttons, 1);

    const screenshot = screenshotOf(system.frontend.written_files.items[0].contents);
    try system.expectBrowser(screenshot, "1/1", browser_hints);
}

test "after a deletion, the browser shows the next older save, then the next newer one, then the list" {
    const rom = buildRom(0, 1, &tone_and_colors);
    var system: TestSystem = undefined;
    system.openMenu(&.{ .{ .name = "a.nes", .contents = &rom }, .{ .name = "b.nes", .contents = &rom } });
    defer system.deinit();
    system.press(.{ .down = 1 });
    saveTimes(&system, 5);
    system.openSaves();
    const files = &system.frontend.written_files;

    system.deleteDisplayedSave();
    try system.expectWrittenFiles(&.{ "games/.save/b/1.sav", "games/.save/b/2.sav", "games/.save/b/3.sav", "games/.save/b/4.sav" });
    try system.expectBrowser(screenshotOf(files.items[3].contents), "1/4", browser_hints_in_game);

    system.press(.{ .down = 1 });
    system.deleteDisplayedSave();
    try system.expectWrittenFiles(&.{ "games/.save/b/1.sav", "games/.save/b/2.sav", "games/.save/b/4.sav" });
    try system.expectBrowser(screenshotOf(files.items[1].contents), "2/3", browser_hints_in_game);

    system.press(.{ .down = 1 });
    system.deleteDisplayedSave();
    try system.expectWrittenFiles(&.{ "games/.save/b/2.sav", "games/.save/b/4.sav" });
    try system.expectBrowser(screenshotOf(files.items[0].contents), "2/2", browser_hints_in_game);

    system.deleteDisplayedSave();
    system.deleteDisplayedSave();
    try system.expectWrittenFiles(&.{});
    try std.testing.expectEqual(.menu, system.shownScreen());
    try system.expectLine(0, "My games");
    try system.expectSelected(3, "b");
}

test "the confirmation of a deletion ignores every button except A and B, and B keeps the save" {
    const rom = buildRom(0, 1, &tone_and_colors);
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();
    saveTimes(&system, 3);
    const screenshot = screenshotOf(system.frontend.written_files.items[1].contents);
    system.openSaves();
    system.press(.{ .down = 1 });

    system.hold(select, 2);
    try system.expectBrowser(screenshot, "2/3", browser_hints_in_game);
    system.hold(.{}, 2);
    try system.expectDeleteConfirmation(screenshot, "2/3");
    for ([_]Controller.Status{ .{ .up = 1 }, .{ .down = 1 }, .{ .left = 1 }, .{ .right = 1 }, select, start }) |buttons| {
        system.press(buttons);
        system.hold(.{}, 1);
        try system.expectDeleteConfirmation(screenshot, "2/3");
    }

    system.press(.{ .b = 1 });
    try system.expectBrowser(screenshot, "2/3", browser_hints_in_game);
    for ([_]Controller.Status{ select, start }) |held| {
        system.askForDeletion();
        for ([_]Controller.Status{ held, .{ .b = 1, .select = held.select, .start = held.start }, held }) |buttons| system.hold(buttons, 1);
        system.hold(.{}, 2);
        try system.expectBrowser(screenshot, "2/3", browser_hints_in_game);
    }
    try std.testing.expectEqual(3, system.frontend.written_files.items.len);
}

test "a failed deletion shows an error and keeps the save, and an unusable save can be deleted" {
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes" }});
    defer system.deinit();
    for ([_][]const u8{ "games/.save/a/1.sav", "games/.save/a/2.sav" }) |path| try system.frontend.writeFile(path, "damaged");
    system.openSaves();
    try system.expectBrowser(null, "1/2", "Damaged save");

    system.frontend.delete_error = error.AccessDenied;
    system.deleteDisplayedSave();
    try system.expectBrowser(null, "1/2", "Cannot delete");

    system.frontend.delete_error = null;
    system.deleteDisplayedSave();
    try system.expectBrowser(null, "1/1", "Damaged save");
    try system.expectWrittenFiles(&.{"games/.save/a/1.sav"});
}

test "a game or a folder of saves that cannot be read shows an error in the list" {
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{
        .{ .path = "games", .files = &.{ .{ .name = "1.nes" }, .{ .name = "2.nes", .contents = null } } },
        .{ .path = "games/.save/1", .files = null },
        .{ .path = "games/.save/2", .files = &.{.{ .name = "1.sav" }} },
    });
    defer system.deinit();

    for ([_][]const u8{ "1", "2" }, 2..) |name, line| {
        system.openSaves();
        try system.expectSelected(line, name);
        try system.expectLine(27, "Cannot read file");
        system.press(.{ .down = 1 });
    }
}

test "a load that fails shows an error in the save browser, and a second attempt can succeed" {
    const rom = buildRom(0, 1, &tone_and_colors);
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();
    saveTimes(&system, 1);
    const save = system.frontend.written_files.items[0].contents;
    system.openSaves();

    system.starting_folder[0].files = &.{.{ .name = "a.nes", .contents = null }};
    system.press(.{ .a = 1 });
    try system.expectBrowser(screenshotOf(save), "1/1", "Cannot read file");

    system.starting_folder[0].files = &.{.{ .name = "a.nes", .contents = &rom }};
    system.press(.{ .a = 1 });
    try std.testing.expectEqual(.game, system.shownScreen());
}

test "losing the controller keeps the save browser open on the same save" {
    const rom = buildRom(0, 1, &tone_and_colors);
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();
    saveTimes(&system, 2);
    const screenshot = screenshotOf(system.frontend.written_files.items[0].contents);
    system.openSaves();
    system.press(.{ .down = 1 });

    system.hold(start, 1);
    system.hold(null, 2);
    try system.expectBrowser(screenshot, "2/2", "No controller connected");
    system.hold(.{}, 2);
    try system.expectBrowser(screenshot, "2/2", browser_hints_in_game);
}

test "a save is numbered after the highest number, other files are ignored and a long name is cut off before the number" {
    const rom = buildRom(0, 1, &record_a_presses);
    const name = "A name that is longer than thirty characters";
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{
        .{ .path = "games", .files = &.{.{ .name = name ++ ".nes", .contents = &rom }} },
        .{ .path = "games/.save/" ++ name, .files = &.{
            .{ .name = "9.sav" }, .{ .name = "11.sav" }, .{ .name = "2.sav" }, .{ .name = "50.sav.tmp" }, .{ .name = "60.txt" }, .{ .name = "x70.sav" },
        } },
    });
    defer system.deinit();
    system.press(.{ .a = 1 });
    system.press(select_start);

    system.press(select);
    system.hold(.{}, 1);

    try system.expectWrittenFiles(&.{"games/.save/" ++ name ++ "/12.sav"});
    try system.expectLine(27, "Saved A name that is longe #12");
}

test "a failure to list the saves does not write a save, which could replace one" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenuWithFolders(&.{
        .{ .path = "games", .files = &.{.{ .name = "a.nes", .contents = &rom }} },
        .{ .path = "games/.save/a", .files = null },
    });
    defer system.deinit();
    system.press(.{ .a = 1 });
    system.press(select_start);

    system.press(select);
    system.hold(.{}, 1);

    try system.expectLine(27, "Cannot save");
    try system.expectWrittenFiles(&.{});
}

test "a button pressed in the frame that releases Select or Start acts in that frame if the release asks for nothing, and otherwise in the next frame if it is still down" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenu(&.{ .{ .name = "1.nes", .contents = &rom }, .{ .name = "2.nes" } });
    defer system.deinit();

    for ([_]Controller.Status{ select, .{ .down = 1 }, .{} }) |buttons| system.hold(buttons, 1);
    system.hold(.{}, 1);
    try system.expectSelected(3, "2");
    system.press(.{ .up = 1 });
    system.press(.{ .a = 1 });
    system.press(select_start);

    for ([_]Controller.Status{ select, .{ .down = 1 }, .{} }) |buttons| system.hold(buttons, 1);
    try std.testing.expectEqual(1, system.frontend.written_files.items.len);
    system.hold(.{}, 1);
    try system.expectSelected(2, "1");

    system.hold(select, 1);
    system.hold(.{ .down = 1 }, 2);
    try std.testing.expectEqual(2, system.frontend.written_files.items.len);
    system.hold(.{}, 1);
    try system.expectSelected(3, "2");
}

test "the frame that deletes the last save still shows it" {
    const rom = buildRom(0, 1, &record_a_presses);
    var system: TestSystem = undefined;
    system.openMenu(&.{.{ .name = "a.nes", .contents = &rom }});
    defer system.deinit();
    saveTimes(&system, 1);
    const screenshot = screenshotOf(system.frontend.written_files.items[0].contents).*;
    system.openSaves();
    system.askForDeletion();

    system.hold(.{ .a = 1 }, 1);
    try system.expectWrittenFiles(&.{});
    try system.expectBrowser(&screenshot, "1/1", browser_hints_in_game);

    system.hold(.{}, 1);
    try system.expectLine(0, "My games");
}
