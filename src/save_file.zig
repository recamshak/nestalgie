//! Layout and integrity of a save. `Nes.save` and `Nes.initFromSave` handle the state in it.
const std = @import("std");

/// Increase it with every change to the layout or to the meaning of the state, which rejects the saves of every game. A
/// change to the length of the state of one mapper does not need it, because `open` rejects the other length.
const format_version = 1;
const identification = "NESTSAVE";

const version_offset = identification.len;
/// The same in every version, like the identification and the version themselves.
const screenshot_offset = version_offset + 4;
const rom_crc32_offset = screenshot_offset + @sizeOf(Screenshot);
const checksum_offset = rom_crc32_offset + 4;
/// The state takes the rest of the save.
pub const state_offset = checksum_offset + 4;

/// NES color indices from 0 to 63.
pub const Screenshot = [240][256]u8;

pub const LoadError = error{ Damaged, IncompatibleVersion, WrongGame };

/// The game that a save has to belong to.
pub const Game = struct {
    /// See `romCrc32`.
    rom_crc32: u32,
    /// See `Nes.saveLen`. Null if the ROM cannot be loaded. The length of its saves is then not checked.
    save_len: ?usize,
};

/// Completes a save that holds its state.
pub fn seal(bytes: []u8, rom: []const u8, screenshot: *const Screenshot) void {
    bytes[0..identification.len].* = identification.*;
    writeU32(bytes, version_offset, format_version);
    @memcpy(bytes[screenshot_offset..][0..@sizeOf(Screenshot)], std.mem.asBytes(screenshot));
    writeU32(bytes, rom_crc32_offset, romCrc32(rom));
    writeU32(bytes, checksum_offset, checksum(bytes));
}

/// Identifies the game of a save.
pub fn romCrc32(rom: []const u8) u32 {
    return std.hash.Crc32.hash(rom);
}

/// Returns the state of an intact save of `game`. Its values can still be invalid.
pub fn open(bytes: []const u8, game: Game) LoadError![]const u8 {
    if (!isIdentified(bytes)) return error.Damaged;
    if (readU32(bytes, version_offset) != format_version) return error.IncompatibleVersion;
    if (bytes.len < state_offset) return error.Damaged;
    if (readU32(bytes, checksum_offset) != checksum(bytes)) return error.Damaged;
    if (readU32(bytes, rom_crc32_offset) != game.rom_crc32) return error.WrongGame;
    if (game.save_len) |save_len| if (bytes.len != save_len) return error.Damaged;
    return bytes[state_offset..];
}

/// Reads the screenshot of a save of any version. The checksum is not verified, because its place depends on the version.
pub fn readScreenshot(bytes: []const u8) error{Damaged}!*const Screenshot {
    if (!isIdentified(bytes) or bytes.len < rom_crc32_offset) return error.Damaged;
    const pixels = bytes[screenshot_offset..rom_crc32_offset];
    for (pixels) |color| if (color >= 64) return error.Damaged;
    return @ptrCast(pixels);
}

fn isIdentified(bytes: []const u8) bool {
    return bytes.len >= screenshot_offset and std.mem.startsWith(u8, bytes, identification);
}

/// Covers everything except itself.
fn checksum(bytes: []const u8) u32 {
    var crc: std.hash.Crc32 = .init();
    crc.update(bytes[0..checksum_offset]);
    crc.update(bytes[state_offset..]);
    return crc.final();
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn writeU32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

const testing = std.testing;
const Cartridge = @import("./cartridge.zig").Cartridge;
const MMC1 = @import("./mapper/mmc1.zig").MMC1;
const HeadlessNes = @import("./test_harness.zig").HeadlessNes;
const LayoutRecorder = @import("./state_stream.zig").LayoutRecorder;
const MapperName = Cartridge.MapperName;

/// Uses every component on every frame, and changes the bank, the mirroring and the period of the scanline IRQ with the
/// frame number.
const TestGame = struct {
    const prg_bank_len = 16 * 1024;
    const chr_bank_len = 8 * 1024;
    const prg_bank_count = 8;
    const chr_bank_count = 4;
    const max_rom_len = 16 + prg_bank_count * prg_bank_len + chr_bank_count * chr_bank_len;

    const Memory = enum { chr_rom, chr_ram };
    const Board = struct { mapper: u8, chr: Memory };
    const boards = [_]Board{
        .{ .mapper = 0, .chr = .chr_ram },
        .{ .mapper = 1, .chr = .chr_rom },
        .{ .mapper = 1, .chr = .chr_ram },
        .{ .mapper = 2, .chr = .chr_ram },
        .{ .mapper = 3, .chr = .chr_rom },
        .{ .mapper = 4, .chr = .chr_rom },
        .{ .mapper = 4, .chr = .chr_ram },
        .{ .mapper = 7, .chr = .chr_ram },
        .{ .mapper = 23, .chr = .chr_rom },
        .{ .mapper = 48, .chr = .chr_rom },
        .{ .mapper = 24, .chr = .chr_rom },
    };
    const mmc1_board: Board = .{ .mapper = 1, .chr = .chr_ram };
    const mmc3_board: Board = .{ .mapper = 4, .chr = .chr_ram };
    const vrc2b_board: Board = .{ .mapper = 23, .chr = .chr_rom };
    const tc0690_board: Board = .{ .mapper = 48, .chr = .chr_rom };
    const vrc6a_board: Board = .{ .mapper = 24, .chr = .chr_rom };

    const reset_address = 0xE100;

    const reset_program = [_]u8{
        0xA9, 0x40, 0x8D, 0x17, 0x40, // LDA #$40; STA $4017 (inhibits the APU frame IRQ)
        0xA9, 0x4F, 0x8D, 0x10, 0x40, // LDA #$4F; STA $4010 (loops the sample)
        0xA9, 0x10, 0x8D, 0x13, 0x40, // LDA #$10; STA $4013
        0xA9, 0x1F, 0x8D, 0x15, 0x40, // LDA #$1F; STA $4015
        0xA9, 0x8F, 0x8D, 0x00, 0x40, // LDA #$8F; STA $4000
        0xA9, 0xF2, 0x8D, 0x01, 0x40, // LDA #$F2; STA $4001
        0xA9, 0x81, 0x8D, 0x08, 0x40, // LDA #$81; STA $4008
        0x8D, 0x0A, 0x40, 0x8D, 0x0B, 0x40, // STA $400A; STA $400B
        0xA9, 0x25, 0x8D, 0x0C, 0x40, // LDA #$25; STA $400C
        0x8D, 0x0E, 0x40, 0x8D, 0x0F, 0x40, // STA $400E; STA $400F
        // Fills CHR-RAM and the nametables.
        0xA9, 0x00, 0x8D, 0x06, 0x20, 0x8D, 0x06, 0x20, // LDA #0; STA $2006; STA $2006
        0xA2, 0x00, 0xA0, 0x30, // LDX #0; LDY #$30
        0xBD, 0x00, 0x80, 0x8D, 0x07, 0x20, // LDA $8000,X; STA $2007
        0xE8, 0xD0, 0xF7, 0x88, 0xD0, 0xF4, // INX; BNE; DEY; BNE
        0xA9, 0x88, 0x8D, 0x00, 0x20, // LDA #$88; STA $2000
        0xA9, 0x1E, 0x8D, 0x01, 0x20, // LDA #$1E; STA $2001
        0x58, // CLI
    };
    const main_loop_address = reset_address + reset_program.len;
    const main_loop = [_]u8{
        0xAD, 0x00, 0x80, 0x65, 0x11, 0x85, 0x11, // LDA $8000; ADC $11; STA $11
        0x4C, main_loop_address & 0xFF, main_loop_address >> 8, // JMP main_loop
    };
    const nmi_address = main_loop_address + main_loop.len;
    const nmi_handler = [_]u8{
        0x48, 0x8A, 0x48, // PHA; TXA; PHA
        0xE6, 0x00, // INC $00 (frame number)
        // Reads one button latched on the previous frame and one of this frame.
        0xAD, 0x16, 0x40, 0x65, 0x02, 0x85, 0x02, // LDA $4016; ADC $02; STA $02
        0x8D, 0x16, 0x40, // STA $4016
        0xAD, 0x16, 0x40, 0x65, 0x02, 0x85, 0x02, // LDA $4016; ADC $02; STA $02
        0xAD, 0x15, 0x40, 0x65, 0x02, 0x85, 0x02, // LDA $4015; ADC $02; STA $02
        0xA5, 0x00, 0x8D, 0x02, 0x40, 0x8D, 0x03, 0x40, // LDA $00; STA $4002; STA $4003
        // Writes and reads VRAM at an address that depends on the frame and on the write toggle of the previous frame.
        0x29, 0x3F, 0x8D, 0x06, 0x20, 0xA5, 0x00, 0x8D, 0x06, 0x20, // AND #$3F; STA $2006; LDA $00; STA $2006
        0xA5, 0x11, 0x8D, 0x07, 0x20, // LDA $11; STA $2007
        0xAD, 0x07, 0x20, 0x65, 0x02, 0x85, 0x02, // LDA $2007; ADC $02; STA $02
        0xAD, 0x02, 0x20, // LDA $2002
        0xA9, 0x3F, 0x8D, 0x06, 0x20, 0xA5, 0x00, 0x8D, 0x06, 0x20, // LDA #$3F; STA $2006; LDA $00; STA $2006
        0xA5, 0x11, 0x8D, 0x07, 0x20, // LDA $11; STA $2007
        0xA6, 0x00, 0x9D, 0x00, 0x02, // LDX $00; STA $0200,X
        0xA9, 0x02, 0x8D, 0x14, 0x40, // LDA #$02; STA $4014
        0x20, mapper_address & 0xFF, mapper_address >> 8, // JSR mapper_routine
        0xA9, 0x88, 0x8D, 0x00, 0x20, // LDA #$88; STA $2000
        // The third write leaves the write toggle set.
        0xA5, 0x00, 0x8D, 0x05, 0x20, 0x8D, 0x05, 0x20, 0x8D, 0x05, 0x20, // LDA $00; 3 × STA $2005
        0x68, 0xAA, 0x68, 0x40, // PLA; TAX; PLA; RTI
    };
    const irq_address = 0xE200;
    const irq_handler = [_]u8{
        0xE6, 0x01, // INC $01
        0x8D, 0x00, 0xE0, 0x8D, 0x01, 0xE0, // STA $E000; STA $E001
        0x40, // RTI
    };
    const tc0690_irq_handler = [_]u8{
        0xE6, 0x01, // INC $01
        0x8D, 0x03, 0xC0, 0x8D, 0x02, 0xC0, // STA $C003; STA $C002
        0x40, // RTI
    };
    const vrc6a_irq_handler = [_]u8{
        0xE6, 0x01, // INC $01
        0x8D, 0x02, 0xF0, // STA $F002
        0x40, // RTI
    };
    const mapper_address = 0xE220;
    const single_register_routine = [_]u8{
        0xA5, 0x00, 0x8D, 0x00, 0x80, // LDA $00; STA $8000
        0x60, // RTS
    };
    /// The number of writes is not a multiple of 5, so that the shift register is partly filled between frames. Every
    /// register is loaded on frames 0 to 127. The first write clears the shift register on frames 128 to 255.
    const mmc1_routine = [_]u8{
        0xA5, 0x00, 0x8D, 0x00, 0x80, // LDA $00; STA $8000
        0x4A, 0x8D, 0x00, 0xA0, // LSR; STA $A000
        0x4A, 0x8D, 0x00, 0xC0, // LSR; STA $C000
        0x4A, 0x8D, 0x00, 0xE0, // LSR; STA $E000
        0x4A, 0x8D, 0x00, 0x80, // LSR; STA $8000
        0x4A, 0x8D, 0x00, 0xA0, // LSR; STA $A000
        0x4A, 0x8D, 0x00, 0xC0, // LSR; STA $C000
        0x4A, 0x8D, 0x00, 0xE0, // LSR; STA $E000
    } ++ prg_ram_routine;
    const mmc3_routine = [_]u8{
        0xA5, 0x00, 0x8D, 0x00, 0x80, // LDA $00; STA $8000
        0x0A, 0x8D, 0x01, 0x80, // ASL; STA $8001
        0xA5, 0x00, 0x4A, 0x8D, 0x00, 0xA0, // LDA $00; LSR; STA $A000
        0x8D, 0x00, 0xC0, 0x8D, 0x01, 0xE0, // STA $C000; STA $E001
    } ++ prg_ram_routine;
    const vrc2b_routine = [_]u8{
        0xA5, 0x00, 0x8D, 0x00, 0x80, // LDA $00; STA $8000
        0x8D, 0x00, 0xB0, 0x8D, 0x03, 0xE0, // STA $B000; STA $E003
        0x4A, 0x8D, 0x00, 0xA0, // LSR; STA $A000
        0x8D, 0x00, 0x90, // STA $9000
        0x8D, 0x01, 0xB0, 0x8D, 0x02, 0xE0, // STA $B001; STA $E002
    } ++ prg_ram_routine;
    const tc0690_routine = [_]u8{
        0xA5, 0x00, 0x8D, 0x00, 0x80, // LDA $00; STA $8000
        0x8D, 0x02, 0x80, 0x8D, 0x00, 0xA0, // STA $8002; STA $A000
        0x8D, 0x00, 0xE0, // STA $E000
        0x4A, 0x8D, 0x01, 0x80, // LSR; STA $8001
        0x8D, 0x03, 0x80, 0x8D, 0x03, 0xA0, // STA $8003; STA $A003
        0x8D, 0x00, 0xC0, 0x8D, 0x02, 0xC0, // STA $C000; STA $C002
        0x60, // RTS
    };
    const vrc6a_routine = [_]u8{
        0xA5, 0x00, 0x29, 0x0C, 0x09, 0x20, 0x8D, 0x03, 0xB0, // LDA $00; AND #$0C; ORA #$20; STA $B003
        0xA5, 0x00, 0x8D, 0x00, 0x80, // LDA $00; STA $8000
        0x8D, 0x00, 0xD0, 0x8D, 0x03, 0xE0, // STA $D000; STA $E003
        0x8D, 0x00, 0xF0, // STA $F000
        0x8D, 0x00, 0x90, 0x8D, 0x01, 0x90, // STA $9000; STA $9001
        0x8D, 0x00, 0xB0, 0x8D, 0x01, 0xB0, // STA $B000; STA $B001
        0xA0, 0x82, 0x8C, 0x02, 0x90, 0x8C, 0x02, 0xA0, 0x8C, 0x02, 0xB0, // LDY #$82; STY $9002; STY $A002; STY $B002
        0x4A, 0x8D, 0x00, 0xC0, // LSR; STA $C000
        0x8D, 0x00, 0xA0, 0x8D, 0x01, 0xA0, // STA $A000; STA $A001
        // Bit 4 of the frame number selects scanline or cycle mode, and divides the periods of the sound channels.
        0x4A, 0x29, 0x04, 0x8D, 0x03, 0x90, // LSR; AND #4; STA $9003
        0x09, 0x03, 0x8D, 0x01, 0xF0, // ORA #3; STA $F001
    } ++ prg_ram_routine;
    const prg_ram_routine = [_]u8{
        0xA6, 0x00, 0xA5, 0x11, 0x9D, 0x00, 0x60, // LDX $00; LDA $11; STA $6000,X
        0x7D, 0x01, 0x60, 0x85, 0x11, // ADC $6001,X; STA $11
        0x60, // RTS
    };

    storage: [max_rom_len]u8 = @splat(0),
    chr_len: usize = 0,

    /// The code is at the same place in every 16 KB bank, so that it runs whatever the mapper maps.
    fn init(board: Board) TestGame {
        var game: TestGame = .{};
        game.chr_len = if (board.chr == .chr_rom) chr_bank_count * chr_bank_len else 0;
        var random: std.Random.DefaultPrng = .init(board.mapper);
        random.fill(game.storage[16..]);
        game.storage[0..8].* = "NES\x1A".* ++ [4]u8{ prg_bank_count, @intCast(game.chr_len / chr_bank_len), board.mapper << 4, board.mapper & 0xF0 };
        for (0..prg_bank_count) |bank_index| {
            const bank = game.storage[16 + bank_index * prg_bank_len ..][0..prg_bank_len];
            place(bank, reset_address, &reset_program);
            place(bank, main_loop_address, &main_loop);
            place(bank, nmi_address, &nmi_handler);
            place(bank, irq_address, switch (board.mapper) {
                24 => &vrc6a_irq_handler,
                48 => &tc0690_irq_handler,
                else => &irq_handler,
            });
            place(bank, mapper_address, switch (board.mapper) {
                1 => &mmc1_routine,
                4 => &mmc3_routine,
                23 => &vrc2b_routine,
                24 => &vrc6a_routine,
                48 => &tc0690_routine,
                else => &single_register_routine,
            });
            for ([_]u16{ nmi_address, reset_address, irq_address }, 0..) |address, index| {
                std.mem.writeInt(u16, bank[0x3FFA + 2 * index ..][0..2], address, .little);
            }
        }
        return game;
    }

    fn place(bank: *[prg_bank_len]u8, address: u16, code: []const u8) void {
        @memcpy(bank[address % prg_bank_len ..][0..code.len], code);
    }

    fn rom(self: *const TestGame) []const u8 {
        return self.storage[0 .. 16 + prg_bank_count * prg_bank_len + self.chr_len];
    }
};

/// Every color, and a different start on every row.
const test_screenshot: Screenshot = screenshot: {
    @setEvalBranchQuota(100_000);
    var screenshot: Screenshot = undefined;
    for (&screenshot, 0..) |*row, y| {
        for (row, 0..) |*color, x| color.* = (x + 3 * y) % 64;
    }
    break :screenshot screenshot;
};

fn runFrame(system: *HeadlessNes, frame: usize) void {
    const buttons: u8 = @truncate(frame *% 37 | 2);
    system.nes.run_one_frame(.draw, @bitCast(buttons));
}

fn runFrames(system: *HeadlessNes, count: usize) void {
    for (0..count) |frame| runFrame(system, frame);
}

fn load(system: *HeadlessNes, rom: []const u8, bytes: []const u8) !void {
    const cartridge = try Cartridge.load(rom, &system.cartridge_memory);
    try system.nes.initFromSave(&system.frontend, cartridge, &system.audio, rom, bytes);
}

/// The caller frees the result with `testing.allocator`.
fn saveOf(system: *HeadlessNes, rom: []const u8) ![]u8 {
    const bytes = try testing.allocator.alloc(u8, @TypeOf(system.nes).saveLen(system.nes.cartridge.mapper));
    system.nes.save(rom, &test_screenshot, bytes);
    return bytes;
}

fn expectSameSave(expected: *HeadlessNes, actual: *HeadlessNes, rom: []const u8) !void {
    const expected_save = try saveOf(expected, rom);
    defer testing.allocator.free(expected_save);
    const actual_save = try saveOf(actual, rom);
    defer testing.allocator.free(actual_save);
    try testing.expectEqualSlices(u8, expected_save, actual_save);
}

fn discardAudio(system: *HeadlessNes) void {
    system.frontend.handed_over_samples = .{};
    system.audio.fill = 0;
}

test "a game restored into a new system continues with the same picture, sound and state on every mapper" {
    testing.log_level = .err;
    for (TestGame.boards) |board| {
        const game: TestGame = .init(board);
        const rom = game.rom();
        for ([_]usize{ 1, 77, 150 }) |frames_before_save| {
            var original: HeadlessNes = undefined;
            try original.init(rom);
            runFrames(&original, frames_before_save);
            const bytes = try saveOf(&original, rom);
            defer testing.allocator.free(bytes);
            try testing.expectEqualDeep(&test_screenshot, try readScreenshot(bytes));

            var restored: HeadlessNes = undefined;
            try restored.init(rom);
            try load(&restored, rom, bytes);
            // A restored game starts a new sample window. The sound is comparable once the original does the same.
            original.nes.apu.startSampleWindow(&original.audio, original.nes.total_cpu_cycles);
            for ([_]*HeadlessNes{ &original, &restored }) |system| {
                discardAudio(system);
                system.frontend.drawn_pixels = .init();
            }

            for (0..80) |frame| {
                runFrame(&original, frame);
                runFrame(&restored, frame);
                try testing.expectEqual(original.frontend.drawn_pixels.final(), restored.frontend.drawn_pixels.final());
                try testing.expectEqualSlices(u8, &original.nes.internal_ram, &restored.nes.internal_ram);
            }
            try original.expectSameAudio(&restored);
            try expectSameSave(&original, &restored, rom);
        }
    }
}

test "the test game covers the state that is hard to restore" {
    testing.log_level = .err;
    const game: TestGame = .init(TestGame.mmc3_board);
    var system: HeadlessNes = undefined;
    try system.init(game.rom());
    runFrames(&system, 77);

    const nes = &system.nes;
    const mmc3 = &nes.cartridge.mapper.mmc3;
    try testing.expect(nes.apu.dmc.isActive() and !nes.apu.dmc.silence);
    try testing.expect(mmc3.scanline_counter.irq_enabled and mmc3.scanline_counter.value > 0);
    try testing.expect(nes.internal_ram[1] > 0);
    try testing.expect(mmc3.bank_registers[6] != 0 and mmc3.bank_registers[0] != 0);
    try testing.expect(nes.cartridge.ppu_memory.currentMirroring() == .vertical);
    try testing.expect(nes.ppu.w == 1 and nes.controller.shift_register != 0);
    try testing.expect(!std.mem.allEqual(u8, &system.cartridge_memory.prg_ram, 0));

    const mmc1_game: TestGame = .init(TestGame.mmc1_board);
    try system.init(mmc1_game.rom());
    runFrames(&system, 77);

    const mmc1 = &nes.cartridge.mapper.mmc1;
    try testing.expect(mmc1.shift_register != MMC1.empty_shift_register);
    try testing.expect(mmc1.prg_mode != .switchable_8000 and mmc1.prg_bank != 0);
    try testing.expect(mmc1.chr_banks[0] != 0 and mmc1.chr_banks[1] != 0);
    try testing.expect(!std.mem.allEqual(u8, &system.cartridge_memory.prg_ram, 0));
    runFrames(&system, 73);
    try testing.expect(mmc1.shift_register != MMC1.empty_shift_register and mmc1.chr_mode == .switchable_4kb);

    const vrc2b_game: TestGame = .init(TestGame.vrc2b_board);
    try system.init(vrc2b_game.rom());
    runFrames(&system, 77);

    const vrc2b = &nes.cartridge.mapper.vrc2b;
    try testing.expect(vrc2b.prg_banks[0] > 1 and vrc2b.prg_banks[1] > 1);
    try testing.expect(vrc2b.chr_banks[0] > 7 and vrc2b.chr_banks[7] > 7);
    try testing.expect(!std.mem.allEqual(u8, &system.cartridge_memory.prg_ram, 0));

    const tc0690_game: TestGame = .init(TestGame.tc0690_board);
    try system.init(tc0690_game.rom());
    runFrames(&system, 77);

    const tc0690 = &nes.cartridge.mapper.tc0690;
    try testing.expect(tc0690.scanline_counter.irq_enabled and tc0690.scanline_counter.value > 0);
    try testing.expect(nes.internal_ram[1] > 0);
    try testing.expect(tc0690.prg_banks[0] > 1 and tc0690.prg_banks[1] > 1);
    try testing.expect(tc0690.chr_2kb_banks[0] > 1 and tc0690.chr_2kb_banks[1] > 1);
    try testing.expect(tc0690.chr_1kb_banks[0] > 7 and tc0690.chr_1kb_banks[3] > 7);

    const vrc6a_game: TestGame = .init(TestGame.vrc6a_board);
    try system.init(vrc6a_game.rom());
    runFrames(&system, 77);

    const vrc6a = &nes.cartridge.mapper.vrc6a;
    const irq_counter = &vrc6a.irq_counter;
    try testing.expect(vrc6a.prg_16kb_bank != 0 and vrc6a.prg_8kb_bank != 0);
    try testing.expect(vrc6a.chr_banks[0] > 7 and vrc6a.chr_banks[7] > 7);
    try testing.expect(irq_counter.enabled and !irq_counter.cycle_mode and irq_counter.prescaler_dots > 0);
    const audio = &vrc6a.audio;
    try testing.expect(audio.pulse1.level() > 0 and audio.pulse1.step > 0);
    try testing.expect(audio.pulse2.divider.enabled and audio.pulse2.control.volume > 0 and audio.pulse2.step > 0);
    try testing.expect(audio.sawtooth.level() > 0);
    try testing.expect(nes.internal_ram[1] > 0);
    try testing.expect(!std.mem.allEqual(u8, &system.cartridge_memory.prg_ram, 0));
    runFrames(&system, 73);
    try testing.expect(audio.frequency_control.divide_periods_by_256);
    try testing.expect(irq_counter.enabled and irq_counter.cycle_mode and irq_counter.counter > irq_counter.reload_value);
}

test "a save made at one sample rate loads at another and the CPU sees the same" {
    testing.log_level = .err;
    const game: TestGame = .init(TestGame.mmc3_board);
    const rom = game.rom();
    var original: HeadlessNes = undefined;
    try original.initWithSampleRate(rom, 48_000);
    runFrames(&original, 77);
    var restored: HeadlessNes = undefined;
    try restored.initWithSampleRate(rom, 22_050);
    const save = try saveOf(&original, rom);
    defer testing.allocator.free(save);
    try load(&restored, rom, save);

    runFrames(&original, 80);
    runFrames(&restored, 80);

    try expectSameSave(&original, &restored, rom);
    const expected_samples = 22_050 * 80 / 60;
    try testing.expectApproxEqRel(expected_samples, @as(f64, @floatFromInt(restored.producedSampleCount())), 0.01);
}

/// Makes the checksum valid again after a change to `bytes` or to its length.
fn reseal(bytes: []u8) void {
    writeU32(bytes, checksum_offset, checksum(bytes));
}

test "each kind of rejected save has its own error and leaves the running game unchanged" {
    testing.log_level = .err;
    const game: TestGame = .init(TestGame.mmc3_board);
    const rom = game.rom();
    var system: HeadlessNes = undefined;
    try system.init(rom);
    runFrames(&system, 20);
    const intact = try saveOf(&system, rom);
    defer testing.allocator.free(intact);
    const modified = try testing.allocator.alloc(u8, intact.len + 1);
    defer testing.allocator.free(modified);
    runFrames(&system, 20);
    const before = std.mem.asBytes(&system).*;

    for ([_]usize{ 0, screenshot_offset - 1, screenshot_offset, state_offset - 1, state_offset, intact.len - 1 }) |truncated_len| {
        try testing.expectError(error.Damaged, load(&system, rom, intact[0..truncated_len]));
    }
    for ([_]usize{ state_offset, intact.len - 1, intact.len + 1 }) |other_len| {
        @memset(modified, 0);
        const kept_len = @min(other_len, intact.len);
        @memcpy(modified[0..kept_len], intact[0..kept_len]);
        reseal(modified[0..other_len]);
        try testing.expectError(error.Damaged, load(&system, rom, modified[0..other_len]));
    }
    const same_len = modified[0..intact.len];
    for ([_]usize{ 0, screenshot_offset, rom_crc32_offset, checksum_offset, state_offset, intact.len - 1 }) |offset| {
        @memcpy(same_len, intact);
        same_len[offset] ^= 0x10;
        try testing.expectError(error.Damaged, load(&system, rom, same_len));
    }

    @memcpy(same_len, intact);
    writeU32(same_len, version_offset, format_version + 1);
    try testing.expectError(error.IncompatibleVersion, load(&system, rom, same_len));
    try testing.expectError(error.IncompatibleVersion, load(&system, rom, same_len[0 .. intact.len - 1]));

    const other_game: TestGame = .init(.{ .mapper = 2, .chr = .chr_ram });
    try testing.expectError(error.WrongGame, load(&system, other_game.rom(), intact));

    @memcpy(same_len, intact);
    @memset(same_len[state_offset..], 0xFF);
    reseal(same_len);
    try testing.expectError(error.Damaged, load(&system, rom, same_len));

    try testing.expectEqualSlices(u8, &before, std.mem.asBytes(&system));
}

test "no value in the state makes the emulator misbehave, even with a valid checksum" {
    testing.log_level = .err;
    const game: TestGame = .init(TestGame.mmc3_board);
    const rom = game.rom();
    var system: HeadlessNes = undefined;
    try system.init(rom);
    runFrames(&system, 77);
    const intact = try saveOf(&system, rom);
    defer testing.allocator.free(intact);
    const modified = try testing.allocator.alloc(u8, intact.len);
    defer testing.allocator.free(modified);

    const memories_len = system.nes.internal_ram.len + @sizeOf(Cartridge.Memory);
    var rejected: usize = 0;
    for (state_offset..intact.len - memories_len) |offset| {
        // The last one is the address of $4015, where a read runs the APU.
        for ([_][]const u8{ "\x00", "\x09", "\xFF", "\x15\x40" }) |values| {
            @memcpy(modified, intact);
            @memcpy(modified[offset..][0..values.len], values);
            reseal(modified);
            load(&system, rom, modified) catch |err| {
                try testing.expectEqual(error.Damaged, err);
                rejected += 1;
                continue;
            };
            // The CPU panics on some instructions, which the emulator only guards against for the code of real games.
            system.nes.cpu.pc = TestGame.main_loop_address;
            runFrames(&system, 1);
        }
    }
    try testing.expect(rejected > 0);
}

const RecordedLayouts = struct {
    shared_buffer: [4096]u8 = undefined,
    mapper_buffer: [1024]u8 = undefined,
    mapper: MapperName = undefined,
    shared_layout: []const u8 = undefined,
    mapper_layout: []const u8 = undefined,

    fn record(self: *RecordedLayouts, board: TestGame.Board) !void {
        const game: TestGame = .init(board);
        var system: HeadlessNes = undefined;
        try system.init(game.rom());
        var recorder: LayoutRecorder = .init(&self.shared_buffer, &self.mapper_buffer);
        system.nes.recordStateLayout(&recorder);
        self.mapper = system.nes.cartridge.mapper;
        self.shared_layout = recorder.shared_layout.buffered();
        self.mapper_layout = recorder.payload_layout.buffered();
    }
};

fn expectLayout(owner: []const u8, expected: []const u8, actual: []const u8) !void {
    testing.expectEqualStrings(expected, actual) catch |err| {
        std.debug.print(
            \\The save layout of {s} changed. Update its expected layout, and increase `format_version` if its comment asks for it.
            \\A new name for the same value needs no new format version.
            \\
        , .{owner});
        return err;
    };
}

test "the save layout of the state that all mappers share is the expected one" {
    testing.log_level = .err;
    for (TestGame.boards) |board| {
        var layouts: RecordedLayouts = .{};
        try layouts.record(board);
        try expectLayout("the state that all mappers share", expected_shared_layout, layouts.shared_layout);
    }
}

test "the save layout of every mapper is the expected one" {
    testing.log_level = .err;
    var mappers_without_board: std.enums.EnumSet(MapperName) = .full;
    var all_expected = true;
    for (TestGame.boards) |board| {
        var layouts: RecordedLayouts = .{};
        try layouts.record(board);
        if (!mappers_without_board.contains(layouts.mapper)) continue;
        mappers_without_board.remove(layouts.mapper);
        const expected = expected_mapper_layouts.get(layouts.mapper) orelse {
            std.debug.print("The mapper {t} has no expected save layout. It is now:\n{s}", .{ layouts.mapper, layouts.mapper_layout });
            all_expected = false;
            continue;
        };
        expectLayout(@tagName(layouts.mapper), expected, layouts.mapper_layout) catch {
            all_expected = false;
        };
    }
    var remaining = mappers_without_board.iterator();
    while (remaining.next()) |mapper| {
        std.debug.print("The mapper {t} has no board in `TestGame.boards`, which its save layout is recorded from.\n", .{mapper});
        all_expected = false;
    }
    try testing.expect(all_expected);
}

/// In the format of `LayoutRecorder`.
const expected_shared_layout =
    \\total_cpu_cycles 8
    \\cpu_lead_dots 4
    \\cpu.pc 2
    \\cpu.a 1
    \\cpu.x 1
    \\cpu.y 1
    \\cpu.s 1
    \\cpu.status.flags 1
    \\cpu.nmi 1
    \\cpu.interrupt_requests.apu_irq 1
    \\cpu.interrupt_requests.mapper_irq 1
    \\cpu.interrupt_requests.nmi 1
    \\ppu.v 2
    \\ppu.t 2
    \\ppu.x 1
    \\ppu.w 1
    \\ppu.ctrl 1
    \\ppu.mask 1
    \\ppu.status 1
    \\ppu.oamaddr 1
    \\ppu.oam 64 x 4
    \\ppu.palette 32 x 1
    \\ppu.latch 1
    \\ppu.ppudata_read_latch 1
    \\ppu.odd_frame 1
    \\apu.sequencer_mode 1 FourSteps=0 FiveSteps=1
    \\apu.sequence_tick 2
    \\apu.disable_interrupt 1
    \\apu.frame_interrupt 1
    \\apu.pulse1.timer.countdown 4
    \\apu.pulse1.period 2
    \\apu.pulse1.envelope.control 1
    \\apu.pulse1.envelope.start 1
    \\apu.pulse1.envelope.divider 1
    \\apu.pulse1.envelope.decay_level 1
    \\apu.pulse1.sweep.enabled 1
    \\apu.pulse1.sweep.mode 1 increase=0 ones_complement=1 twos_complement=2
    \\apu.pulse1.sweep.shift 1
    \\apu.pulse1.sweep.period 1
    \\apu.pulse1.sweep.counter 1
    \\apu.pulse1.length_counter.count 1
    \\apu.pulse1.length_counter.halted 1
    \\apu.pulse1.length_counter.enabled 1
    \\apu.pulse1.duty 1 one_eighth=0 one_quarter=1 one_half=2 three_quarter=3
    \\apu.pulse1.sequencer_step 1
    \\apu.pulse2.timer.countdown 4
    \\apu.pulse2.period 2
    \\apu.pulse2.envelope.control 1
    \\apu.pulse2.envelope.start 1
    \\apu.pulse2.envelope.divider 1
    \\apu.pulse2.envelope.decay_level 1
    \\apu.pulse2.sweep.enabled 1
    \\apu.pulse2.sweep.mode 1 increase=0 ones_complement=1 twos_complement=2
    \\apu.pulse2.sweep.shift 1
    \\apu.pulse2.sweep.period 1
    \\apu.pulse2.sweep.counter 1
    \\apu.pulse2.length_counter.count 1
    \\apu.pulse2.length_counter.halted 1
    \\apu.pulse2.length_counter.enabled 1
    \\apu.pulse2.duty 1 one_eighth=0 one_quarter=1 one_half=2 three_quarter=3
    \\apu.pulse2.sequencer_step 1
    \\apu.triangle.timer_period 2
    \\apu.triangle.timer.countdown 4
    \\apu.triangle.linear_counter 1
    \\apu.triangle.linear_counter_reload_value 1
    \\apu.triangle.linear_counter_reload_flag 1
    \\apu.triangle.control_flag 1
    \\apu.triangle.length_counter.count 1
    \\apu.triangle.length_counter.halted 1
    \\apu.triangle.length_counter.enabled 1
    \\apu.triangle.sequencer_step 1
    \\apu.noise.mode 1
    \\apu.noise.shift_register 2
    \\apu.noise.envelope.control 1
    \\apu.noise.envelope.start 1
    \\apu.noise.envelope.divider 1
    \\apu.noise.envelope.decay_level 1
    \\apu.noise.period 2
    \\apu.noise.timer.countdown 4
    \\apu.noise.length_counter.count 1
    \\apu.noise.length_counter.halted 1
    \\apu.noise.length_counter.enabled 1
    \\apu.dmc.timer.countdown 4
    \\apu.dmc.period 2
    \\apu.dmc.loop 1
    \\apu.dmc.irq_enabled 1
    \\apu.dmc.interrupt 1
    \\apu.dmc.sample_address 2
    \\apu.dmc.sample_length 2
    \\apu.dmc.current_address 2
    \\apu.dmc.bytes_remaining 2
    \\apu.dmc.sample_buffer 1 + 1
    \\apu.dmc.shift_register 1
    \\apu.dmc.bits_remaining 1
    \\apu.dmc.silence 1
    \\apu.dmc.output 1
    \\controller.shift_register 1
    \\cartridge.mirroring 1 horizontal=0 vertical=1 first_nametable_only=2 second_nametable_only=3
    \\cartridge.mapper payload
    \\internal_ram 2048
    \\vram 2048
    \\chr_ram 8192
    \\prg_ram 8192
    \\
;

const expected_mapper_layouts: std.enums.EnumMap(MapperName, []const u8) = .init(.{
    .nrom = "",
    .mmc1 =
    \\shift_register 1
    \\prg_mode 1 switchable_32kb=0 switchable_32kb_alias=1 switchable_c000=2 switchable_8000=3
    \\chr_mode 1 switchable_8kb=0 switchable_4kb=1
    \\chr_banks 2 x 1
    \\prg_bank 1
    \\
    ,
    .uxrom =
    \\selected_bank 1
    \\
    ,
    .cnrom =
    \\selected_bank 1
    \\
    ,
    .mmc3 =
    \\bank_select 1
    \\bank_registers 8 x 1
    \\scanline_counter.value 1
    \\scanline_counter.reload_value 1
    \\scanline_counter.reload_requested 1
    \\scanline_counter.irq_enabled 1
    \\scanline_counter.irq 1
    \\
    ,
    .axrom =
    \\selected_bank 1
    \\
    ,
    .vrc2b =
    \\prg_banks 2 x 1
    \\chr_banks 8 x 1
    \\
    ,
    .tc0690 =
    \\prg_banks 2 x 1
    \\chr_2kb_banks 2 x 1
    \\chr_1kb_banks 4 x 1
    \\scanline_counter.value 1
    \\scanline_counter.reload_value 1
    \\scanline_counter.reload_requested 1
    \\scanline_counter.irq_enabled 1
    \\scanline_counter.irq 1
    \\
    ,
    .vrc6a =
    \\prg_16kb_bank 1
    \\prg_8kb_bank 1
    \\chr_banks 8 x 1
    \\irq_counter.reload_value 1
    \\irq_counter.counter 1
    \\irq_counter.prescaler_dots 2
    \\irq_counter.enabled 1
    \\irq_counter.enabled_after_acknowledge 1
    \\irq_counter.cycle_mode 1
    \\irq_counter.irq 1
    \\audio.frequency_control 1
    \\audio.pulse1.control 1
    \\audio.pulse1.divider.period 2
    \\audio.pulse1.divider.enabled 1
    \\audio.pulse1.divider.timer.countdown 4
    \\audio.pulse1.step 1
    \\audio.pulse2.control 1
    \\audio.pulse2.divider.period 2
    \\audio.pulse2.divider.enabled 1
    \\audio.pulse2.divider.timer.countdown 4
    \\audio.pulse2.step 1
    \\audio.sawtooth.accumulator_rate 1
    \\audio.sawtooth.divider.period 2
    \\audio.sawtooth.divider.enabled 1
    \\audio.sawtooth.divider.timer.countdown 4
    \\audio.sawtooth.accumulator 1
    \\audio.sawtooth.step 1
    \\
    ,
});

test "the screenshot of a save with another format version can be read" {
    // The place of the screenshot after 8 bytes of identification and 4 bytes of version never changes.
    const other_version = "NESTSAVE" ++ [_]u8{ 0x39, 0x30, 0, 0 } ++ std.mem.asBytes(&test_screenshot).* ++ "unknown contents";
    try testing.expectEqualDeep(&test_screenshot, try readScreenshot(other_version));

    try testing.expectError(error.Damaged, readScreenshot(other_version[0 .. screenshot_offset + 1000]));
    var invalid_color = other_version.*;
    invalid_color[screenshot_offset] = 64;
    try testing.expectError(error.Damaged, readScreenshot(&invalid_color));
}
