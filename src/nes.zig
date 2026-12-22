const std = @import("std");
const Cartridge = @import("./cartridge.zig").Cartridge;
const CPU = @import("./cpu.zig");
const PPU = @import("./ppu.zig").PPU;
const dots_per_cpu_cycle = @import("./ppu.zig").dots_per_cpu_cycle;
const APU = @import("./apu.zig").APU;
const AudioOutput = @import("./apu.zig").AudioOutput;
const Controller = @import("./controller.zig");
const frontend_contract = @import("./frontend.zig");

const oam_dma_cycles: u32 = 513;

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
        oam_dma_pending: bool = false,
        total_cpu_cycles: u64 = 0,
        /// PPU dots the CPU has run beyond the PPU. It carries into the next frame.
        cpu_lead_dots: u32 = 0,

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
                        self.oam_dma_pending = true;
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
        pub fn init(self: *Self, frontend: *Frontend, cartridge: Cartridge, audio: AudioOutput) void {
            self.* = .{
                .frontend = frontend,
                .cpu = Cpu{ .bus = self },
                .ppu = PPU(Self, Cpu, Frontend){
                    .cpu = &self.cpu,
                    .frontend = frontend,
                    .bus = self,
                },
                .apu = Apu.init(&self.cpu, self, frontend, audio),
                .controller = .{},
                .cartridge = cartridge,
            };
            const pc_lo = @as(u16, self.read_u8(0xfffc));
            const pc_hi = @as(u16, self.read_u8(0xfffd));
            self.cpu.pc = (pc_hi << 8) | pc_lo;
        }

        /// The main loop of every frontend. `Frontend.swapAudioBuffer` paces it.
        pub fn run(self: *Self) void {
            while (self.frontend.pollInput() == .keep_running) {
                self.run_one_frame();
                self.frontend.presentFrame();
            }
        }

        pub fn run_one_frame(self: *Self) void {
            var end_of_frame = false;
            while (!end_of_frame) {
                const ppu_dots, end_of_frame = self.ppu.progress();
                while (self.cpu_lead_dots < ppu_dots) {
                    const cpu_cycles = self.stepCpu();
                    self.apu.run(cpu_cycles);
                    self.cpu_lead_dots += cpu_cycles * dots_per_cpu_cycle;
                }
                self.cpu_lead_dots -= ppu_dots;
            }
        }

        /// Executes one instruction, plus the OAM DMA it triggers, and returns the CPU cycles taken.
        pub fn stepCpu(self: *Self) u32 {
            var cycles: u32 = self.cpu.execute_next_op();
            if (self.oam_dma_pending) {
                self.oam_dma_pending = false;
                // The DMA waits one extra cycle to start on an even (get) cycle.
                const starts_on_odd_cycle = (self.total_cpu_cycles + cycles) % 2 == 1;
                cycles += oam_dma_cycles + @intFromBool(starts_on_odd_cycle);
            }
            self.total_cpu_cycles += cycles;
            return cycles;
        }
    };
}

const test_harness = @import("./test_harness.zig");
const buildRom = test_harness.buildRom;
const HeadlessNes = test_harness.HeadlessNes;

test "controller input and audio samples are routed through the frontend" {
    const rom = buildRom(0, 1, &.{
        0xA9, 0x01, 0x8D, 0x16, 0x40, // LDA #1; STA $4016
        0xA9, 0x00, 0x8D, 0x16, 0x40, // LDA #0; STA $4016
        0xAD, 0x16, 0x40, 0x85, 0x00, // LDA $4016; STA $00
        0xAD, 0x16, 0x40, 0x85, 0x01, // LDA $4016; STA $01
        0x4C, 0x14, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    system.frontend.controller1 = .{ .a = 1 };

    system.nes.run_one_frame();

    try std.testing.expectEqual(@as(u8, 1), system.nes.internal_ram[0]);
    try std.testing.expectEqual(@as(u8, 0), system.nes.internal_ram[1]);
    try std.testing.expect(system.producedSampleCount() > 700);
}

test "the main loop runs and presents one frame per input poll until the frontend stops it" {
    const rom = buildRom(0, 1, &enable_background ++ [_]u8{
        0x4C, 0x05, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    system.frontend.frames_before_stop = 3;

    system.nes.run();

    try std.testing.expectEqual(@as(usize, 3), system.frontend.presented_frames);
    try std.testing.expectEqual(@as(usize, 4), system.frontend.input_polls);
    try std.testing.expectApproxEqAbs(3 * ntsc_cpu_cycles_per_frame, @as(f64, @floatFromInt(system.nes.total_cpu_cycles)), 10);
}

test "UxROM switches PRG banks of a read-only ROM" {
    const rom = buildRom(2, 4, &.{
        0xA9, 0x02, 0x8D, 0x00, 0x80, // LDA #2; STA $8000
        0xAD, 0x00, 0x80, 0x85, 0x00, // LDA $8000; STA $00
        0x4C, 0x0A, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    system.nes.run_one_frame();

    try std.testing.expectEqual(@as(u8, 2), system.nes.internal_ram[0]);
}

test "PPU writes to CHR-RAM land in caller-owned cartridge memory" {
    const rom = buildRom(0, 1, &.{
        0xA9, 0x00, 0x8D, 0x06, 0x20, 0x8D, 0x06, 0x20, // LDA #0; STA $2006; STA $2006
        0xA9, 0x5A, 0x8D, 0x07, 0x20, // LDA #$5A; STA $2007
        0x4C, 0x0D, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    system.nes.run_one_frame();

    try std.testing.expectEqual(@as(u8, 0x5A), system.cartridge_memory.chr_ram[0]);
}

test "a ROM without PRG-ROM is rejected" {
    var rom = buildRom(0, 1, &.{0x4C});
    rom[4] = 0;
    var memory: Cartridge.Memory = .{};
    try std.testing.expectError(error.MissingPrgRom, Cartridge.load(&rom, &memory));
}

test "a ROM shorter than its header declares is rejected" {
    const rom = buildRom(0, 1, &.{0x4C});
    var memory: Cartridge.Memory = .{};
    try std.testing.expectError(error.TruncatedRom, Cartridge.load(rom[0 .. rom.len - 1], &memory));
}

const ntsc_cpu_cycles_per_frame = 29780.5;
const ntsc_cpu_cycles_per_frame_without_rendering = 341.0 * 262.0 / @as(f64, dots_per_cpu_cycle);

/// Runs `frame_count` frames and returns the CPU cycles the APU received, net of
/// the cycles the CPU ran ahead of the PPU at the end of the last frame.
fn apuCyclesOverFrames(program: []const u8, frame_count: u32) !f64 {
    const rom = buildRom(0, 1, program);
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    for (0..frame_count) |_| system.nes.run_one_frame();
    const cpu_lead_cycles = @as(f64, @floatFromInt(system.nes.cpu_lead_dots)) / dots_per_cpu_cycle;
    return @as(f64, @floatFromInt(system.nes.apu.elapsed_cycles)) - cpu_lead_cycles;
}

const enable_background = [_]u8{ 0xA9, 0x08, 0x8D, 0x01, 0x20 }; // LDA #$08; STA $2001

test "with rendering enabled the APU receives 29780.5 CPU cycles per frame" {
    const frame_count = 60;
    const cycles = try apuCyclesOverFrames(&enable_background ++ [_]u8{
        0x4C, 0x05, 0xC1, // JMP *
    }, frame_count);
    try std.testing.expectApproxEqAbs(frame_count * ntsc_cpu_cycles_per_frame, cycles, 1);
}

test "with repeated OAM DMA the APU receives 29780.5 CPU cycles per frame" {
    const frame_count = 60;
    const cycles = try apuCyclesOverFrames(&enable_background ++ [_]u8{
        0xA9, 0x02, 0x8D, 0x14, 0x40, // LDA #$02; STA $4014
        0x4C, 0x05, 0xC1, // JMP $C105
    }, frame_count);
    try std.testing.expectApproxEqAbs(frame_count * ntsc_cpu_cycles_per_frame, cycles, 1);
}

test "with rendering disabled every frame lasts 341 x 262 PPU dots" {
    const frame_count = 60;
    const cycles = try apuCyclesOverFrames(&.{
        0x4C, 0x00, 0xC1, // JMP *
    }, frame_count);
    try std.testing.expectApproxEqAbs(frame_count * ntsc_cpu_cycles_per_frame_without_rendering, cycles, 1);
}

/// Runs the two instructions of `program` and returns the cycles they took, OAM DMA included.
fn cyclesOfTwoInstructions(program: []const u8) !u32 {
    const rom = buildRom(0, 1, program);
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    return system.nes.stepCpu() + system.nes.stepCpu();
}

test "OAM DMA starting on an even CPU cycle takes 513 cycles" {
    const cycles = try cyclesOfTwoInstructions(&.{
        0xA9, 0x02, 0x8D, 0x14, 0x40, // LDA #$02; STA $4014
    });
    try std.testing.expectEqual(2 + 4 + 513, cycles);
}

test "OAM DMA starting on an odd CPU cycle takes 514 cycles" {
    const cycles = try cyclesOfTwoInstructions(&.{
        0xA5, 0x00, 0x8D, 0x14, 0x40, // LDA $00; STA $4014
    });
    try std.testing.expectEqual(3 + 4 + 514, cycles);
}
