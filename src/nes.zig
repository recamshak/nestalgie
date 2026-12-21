const std = @import("std");
const Cartridge = @import("./cartridge.zig").Cartridge;
const CPU = @import("./cpu.zig");
const PPU = @import("./ppu.zig").PPU;
const APU = @import("./apu.zig").APU;
const Controller = @import("./controller.zig");
const frontend_contract = @import("./frontend.zig");

pub fn Nes(comptime Frontend: type) type {
    comptime frontend_contract.assertValid(Frontend);
    return struct {
        const Self = @This();
        const Cpu = CPU.Nes6502(Self);
        const Apu = APU(Cpu, Self, Frontend);

        frontend: *Frontend,
        cpu: Cpu,
        ppu: PPU(Self, Cpu, Frontend),
        apu: Apu,
        controller: Controller,
        cartridge: Cartridge,

        internal_ram: [2048]u8 = @splat(0),
        // Additional cycles from a DMA write
        additional_cycles: u16 = 0,

        pub inline fn read_u8(self: *Self, address: u16) u8 {
            return switch (address & 0xE000) {
                0x0000 => self.internal_ram[address & 0x07FF],
                0x2000 => self.ppu.read_u8(address),
                0x4000 => switch (address) {
                    0x4016 => self.controller.readController1(),
                    0x4017 => self.controller.readController2(),
                    else => 0, // TODO: add missing mappings
                },
                else => self.cartridge.read_u8(address),
            };
        }

        pub inline fn getPointer(self: *Self, address: u16) [*]const u8 {
            return switch (address & 0xE000) {
                0x0000 => return self.internal_ram[address & 0x07FF ..].ptr,
                0x2000, 0x4000 => @panic("Cannot get pointer"),
                else => self.cartridge.getPointer(address),
            };
        }

        pub inline fn write_u8(self: *Self, address: u16, value: u8) void {
            switch (address & 0xE000) {
                0x0000 => self.internal_ram[address & 0x07FF] = value,
                0x2000 => self.ppu.write_u8(address, value),
                0x4000 => switch (address) {
                    0x4000 => self.apu.write_pulse1_ctrl(@bitCast(value)),
                    0x4001 => self.apu.write_pulse1_sweep(@bitCast(value)),
                    0x4002 => self.apu.write_pulse1_timer_lo(value),
                    0x4003 => self.apu.write_pulse1_timer_hi(@bitCast(value)),
                    0x4004 => self.apu.write_pulse2_ctrl(@bitCast(value)),
                    0x4005 => self.apu.write_pulse2_sweep(@bitCast(value)),
                    0x4006 => self.apu.write_pulse2_timer_lo(value),
                    0x4007 => self.apu.write_pulse2_timer_hi(@bitCast(value)),
                    0x4008 => self.apu.write_triangle_ctrl(value),
                    0x400A => self.apu.write_triangle_timer_lo(value),
                    0x400B => self.apu.write_triangle_timer_hi(value),
                    0x400C => self.apu.write_noise_ctrl(@bitCast(value)),
                    0x400E => self.apu.write_noise_period(@bitCast(value)),
                    0x400F => self.apu.write_noise_length(@bitCast(value)),
                    0x4014 => {
                        const base_address = @as(u16, value) << 8;
                        const p = self.getPointer(base_address);
                        self.ppu.dmaCopy(p);
                        self.additional_cycles = 512;
                    },
                    0x4015 => self.apu.write_status(@bitCast(value)),
                    0x4016 => self.controller.latch(self.frontend.fetchController1()),
                    else => {},
                },
                else => self.cartridge.write_u8(address, value),
            }
        }

        pub inline fn ppu_read(self: *Self, address: u16) u8 {
            return switch (address & 0xFF00) {
                0x3F00 => self.ppu.paletteRead(address),
                else => self.cartridge.ppu_read(address),
            };
        }

        pub inline fn ppu_write_u8(self: *Self, address: u16, value: u8) void {
            switch (address & 0xFF00) {
                0x3F00 => self.ppu.paletteWrite(address, value),
                else => self.cartridge.ppu_write(address, value),
            }
        }

        /// Initializes in place because components keep pointers into `self`.
        pub fn init(self: *Self, frontend: *Frontend, cartridge: Cartridge) void {
            self.* = .{
                .frontend = frontend,
                .cpu = Cpu{ .bus = self },
                .ppu = PPU(Self, Cpu, Frontend){
                    .cpu = &self.cpu,
                    .frontend = frontend,
                    .bus = self,
                },
                .apu = Apu{
                    .cpu = &self.cpu,
                    .frontend = frontend,
                },
                .controller = .{},
                .cartridge = cartridge,
            };
            self.apu.init(self);
            const pc_lo = @as(u16, self.read_u8(0xfffc));
            const pc_hi = @as(u16, self.read_u8(0xfffd));
            self.cpu.pc = (pc_hi << 8) | pc_lo;
        }

        pub fn run_one_frame(self: *Self) void {
            var end_of_frame = false;
            var cpu_cycle_drift: u32 = 0;
            while (!end_of_frame) {
                const ppu_cpu_cycle, end_of_frame = self.ppu.progress();
                const cpu_cycle_budget = ppu_cpu_cycle - cpu_cycle_drift;
                const actual_cpu_cycle = self.cpu.progress(cpu_cycle_budget);
                for (0..actual_cpu_cycle) |_| self.apu.tick();
                cpu_cycle_drift = actual_cpu_cycle - cpu_cycle_budget;
            }
            self.apu.newFrame();
        }
    };
}

const TestFrontend = struct {
    palette: [64]u8 = std.simd.iota(u8, 64),
    controller1: Controller.Status = .{},
    audio_sample_count: usize = 0,

    pub fn draw(_: *TestFrontend, _: u8, _: [256]u8) void {}

    pub fn queueAudioSample(self: *TestFrontend, _: u8) void {
        self.audio_sample_count += 1;
    }

    pub fn fetchController1(self: *TestFrontend) Controller.Status {
        return self.controller1;
    }
};

const prg_bank_size: usize = 16 * 1024;
const program_address = 0xC100;

/// Builds an iNES image with CHR-RAM whose PRG banks start with their own index.
/// `program` runs from `program_address` in the last bank and must end in a loop.
fn buildTestRom(comptime mapper_id: u8, comptime prg_bank_count: u8, program: []const u8) [16 + prg_bank_count * prg_bank_size]u8 {
    var rom: [16 + prg_bank_count * prg_bank_size]u8 = @splat(0);
    rom[0..4].* = "NES\x1A".*;
    rom[4] = prg_bank_count;
    rom[6] = (mapper_id & 0x0F) << 4;
    rom[7] = mapper_id & 0xF0;
    const prg_rom = rom[16..];
    for (0..prg_bank_count) |bank| prg_rom[bank * prg_bank_size] = @intCast(bank);
    const last_bank = prg_rom[(prg_bank_count - 1) * prg_bank_size ..];
    @memcpy(last_bank[program_address & 0x3FFF ..][0..program.len], program);
    std.mem.writeInt(u16, last_bank[0x3FFC..0x3FFE], program_address, .little);
    return rom;
}

const TestSystem = struct {
    frontend: TestFrontend = .{},
    cartridge_memory: Cartridge.Memory = .{},
    nes: Nes(TestFrontend) = undefined,

    fn init(self: *TestSystem, rom: []const u8) !void {
        self.* = .{};
        self.nes.init(&self.frontend, try Cartridge.load(rom, &self.cartridge_memory));
    }
};

test "controller input and audio samples are routed through the frontend" {
    const rom = buildTestRom(0, 1, &.{
        0xA9, 0x01, 0x8D, 0x16, 0x40, // LDA #1; STA $4016
        0xA9, 0x00, 0x8D, 0x16, 0x40, // LDA #0; STA $4016
        0xAD, 0x16, 0x40, 0x85, 0x00, // LDA $4016; STA $00
        0xAD, 0x16, 0x40, 0x85, 0x01, // LDA $4016; STA $01
        0x4C, 0x14, 0xC1, // JMP *
    });
    var system: TestSystem = undefined;
    try system.init(&rom);
    system.frontend.controller1 = .{ .a = 1 };

    system.nes.run_one_frame();

    try std.testing.expectEqual(@as(u8, 1), system.nes.internal_ram[0]);
    try std.testing.expectEqual(@as(u8, 0), system.nes.internal_ram[1]);
    try std.testing.expect(system.frontend.audio_sample_count > 700);
}

test "UxROM switches PRG banks of a read-only ROM" {
    const rom = buildTestRom(2, 4, &.{
        0xA9, 0x02, 0x8D, 0x00, 0x80, // LDA #2; STA $8000
        0xAD, 0x00, 0x80, 0x85, 0x00, // LDA $8000; STA $00
        0x4C, 0x0A, 0xC1, // JMP *
    });
    var system: TestSystem = undefined;
    try system.init(&rom);

    system.nes.run_one_frame();

    try std.testing.expectEqual(@as(u8, 2), system.nes.internal_ram[0]);
}

test "PPU writes to CHR-RAM land in caller-owned cartridge memory" {
    const rom = buildTestRom(0, 1, &.{
        0xA9, 0x00, 0x8D, 0x06, 0x20, 0x8D, 0x06, 0x20, // LDA #0; STA $2006; STA $2006
        0xA9, 0x5A, 0x8D, 0x07, 0x20, // LDA #$5A; STA $2007
        0x4C, 0x0D, 0xC1, // JMP *
    });
    var system: TestSystem = undefined;
    try system.init(&rom);

    system.nes.run_one_frame();

    try std.testing.expectEqual(@as(u8, 0x5A), system.cartridge_memory.chr_ram[0]);
}

test "a ROM without PRG-ROM is rejected" {
    var rom = buildTestRom(0, 1, &.{0x4C});
    rom[4] = 0;
    var memory: Cartridge.Memory = .{};
    try std.testing.expectError(error.MissingPrgRom, Cartridge.load(&rom, &memory));
}

test "a ROM shorter than its header declares is rejected" {
    const rom = buildTestRom(0, 1, &.{0x4C});
    var memory: Cartridge.Memory = .{};
    try std.testing.expectError(error.TruncatedRom, Cartridge.load(rom[0 .. rom.len - 1], &memory));
}
