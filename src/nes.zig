const std = @import("std");
const Cartridge = @import("./cartridge.zig").Cartridge;
const PpuMemory = @import("./mapper/ppu_memory.zig").PpuMemory;
const CPU = @import("./cpu.zig");
const PPU = @import("./ppu.zig").PPU;
const dots_per_cpu_cycle = @import("./ppu.zig").dots_per_cpu_cycle;
const APU = @import("./apu.zig").APU;
const AudioOutput = @import("./apu.zig").AudioOutput;
const Controller = @import("./controller.zig");
const frontend_contract = @import("./frontend.zig");
const FrameVideo = frontend_contract.FrameVideo;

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
                    0x4015 => self.apu.readStatus(self.total_cpu_cycles),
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
                    0x4000...0x4013, 0x4015, 0x4017 => self.apu.writeRegister(self.total_cpu_cycles, address, value),
                    0x4014 => {
                        const base_address = @as(u16, value) << 8;
                        const p = self.getPointer(base_address);
                        self.ppu.dmaCopy(p);
                        self.oam_dma_pending = true;
                    },
                    0x4016 => self.controller.latch(self.frontend.fetchController1()),
                    else => {},
                },
                else => self.cartridge.write_u8(address, value),
            }
        }

        pub inline fn ppuMemory(self: *const Self) *const PpuMemory {
            return self.cartridge.ppuMemory();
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

        /// The main loop of every frontend. `Frontend.swapAudioBuffer` paces it,
        /// and `Frontend.drawNextFrame` decides which frames are drawn.
        pub fn run(self: *Self) void {
            while (self.frontend.pollInput() == .keep_running) {
                if (self.frontend.drawNextFrame()) {
                    self.run_one_frame(.draw);
                    self.frontend.presentFrame();
                } else {
                    self.run_one_frame(.skip);
                }
            }
        }

        /// A skipped frame writes no pixels. Its audio and CPU-visible state are the same as a drawn frame.
        pub fn run_one_frame(self: *Self, video: FrameVideo) void {
            while (!self.runScanline(video)) {}
        }

        /// Returns whether the scanline is the last one of the frame.
        pub fn runScanline(self: *Self, video: FrameVideo) bool {
            const ppu_dots, const end_of_frame = self.ppu.progress(video);
            while (self.cpu_lead_dots < ppu_dots) {
                if (self.cpu.isIdle()) {
                    self.repeatJumpUntil(ppu_dots);
                    break;
                }
                const cpu_cycles = self.stepCpu();
                self.cpu_lead_dots += cpu_cycles * dots_per_cpu_cycle;
            }
            self.cpu_lead_dots -= ppu_dots;
            // The IRQ line can rise up to one scanline late, which is unobservable because the CPU ignores it.
            // A CPU that handles IRQs has to stop at the next APU interrupt and catch up there.
            // `repeatJumpUntil` then also has to stop at that interrupt.
            self.apu.catchUp(self.total_cpu_cycles);
            return end_of_frame;
        }

        /// Adds the time of the whole jumps that an idle CPU executes to reach `ppu_dots`.
        fn repeatJumpUntil(self: *Self, ppu_dots: u32) void {
            const dots_per_jump = CPU.absolute_jmp_cycles * dots_per_cpu_cycle;
            const jumps = std.math.divCeil(u32, ppu_dots - self.cpu_lead_dots, dots_per_jump) catch unreachable;
            self.cpu_lead_dots += jumps * dots_per_jump;
            self.total_cpu_cycles += jumps * CPU.absolute_jmp_cycles;
        }

        /// Executes one instruction, plus the OAM DMA it triggers, and returns the CPU cycles taken.
        /// APU register writes take effect at the first cycle of the instruction.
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

    system.nes.run_one_frame(.draw);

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

/// Plays a pulse tone and changes its pitch on every VBlank it sees in PPUSTATUS.
const vblank_paced_tone = [_]u8{
    0xA9, 0x18, 0x8D, 0x01, 0x20, // LDA #$18; STA $2001
    0xA9, 0x01, 0x8D, 0x15, 0x40, // LDA #$01; STA $4015
    0xA9, 0xBF, 0x8D, 0x00, 0x40, // LDA #$BF; STA $4000
    0xA9, 0xFD, 0x8D, 0x02, 0x40, // LDA #$FD; STA $4002
    0xA9, 0x08, 0x8D, 0x03, 0x40, // LDA #$08; STA $4003
    0x2C, 0x02, 0x20, // $C119: BIT $2002
    0x10, 0xFB, // BPL $C119
    0xE6, 0x00, // INC $00
    0xA5, 0x00, 0x8D, 0x02, 0x40, // LDA $00; STA $4002
    0x4C, 0x19, 0xC1, // JMP $C119
};

test "the main loop draws only the frames the frontend is ready for" {
    const rom = buildRom(0, 1, &vblank_paced_tone);
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    system.frontend.frames_before_stop = 6;
    system.frontend.skip_every_other_frame = true;

    system.nes.run();

    try std.testing.expectEqual(@as(usize, 6), system.frontend.draw_decisions);
    try std.testing.expectEqual(@as(usize, 3), system.frontend.presented_frames);
    try std.testing.expectEqual(@as(usize, 3 * 240), system.frontend.drawn_scanlines);
    try std.testing.expectApproxEqAbs(6 * ntsc_cpu_cycles_per_frame, @as(f64, @floatFromInt(system.nes.total_cpu_cycles)), 10);
}

test "skipping every other frame produces the same audio samples and CPU-visible state as drawing every frame" {
    const rom = buildRom(0, 1, &vblank_paced_tone);
    var drawn: HeadlessNes = undefined;
    try drawn.init(&rom);
    var skipping: HeadlessNes = undefined;
    try skipping.init(&rom);
    for ([_]*HeadlessNes{ &drawn, &skipping }) |system| system.frontend.frames_before_stop = 20;
    skipping.frontend.skip_every_other_frame = true;

    drawn.nes.run();
    skipping.nes.run();

    try std.testing.expectEqual(@as(usize, 10), skipping.frontend.presented_frames);
    try std.testing.expect(drawn.nes.internal_ram[0] >= 19);
    try std.testing.expect(drawn.frontend.handed_over_samples.max > 0);
    try std.testing.expectEqual(drawn.frontend.handed_over_samples.count, skipping.frontend.handed_over_samples.count);
    try std.testing.expectEqual(drawn.frontend.handed_over_samples.checksum.final(), skipping.frontend.handed_over_samples.checksum.final());
    try std.testing.expectEqualSlices(i16, drawn.frontend.fillingAudioBuffer()[0..drawn.nes.apu.audio_buffer_fill], skipping.frontend.fillingAudioBuffer()[0..skipping.nes.apu.audio_buffer_fill]);
    try std.testing.expectEqual(drawn.nes.total_cpu_cycles, skipping.nes.total_cpu_cycles);
    try std.testing.expectEqualSlices(u8, &drawn.nes.internal_ram, &skipping.nes.internal_ram);
    try std.testing.expectEqual(drawn.nes.ppu.status, skipping.nes.ppu.status);
    try std.testing.expectEqual(drawn.nes.ppu.v, skipping.nes.ppu.v);
    try std.testing.expectEqual(drawn.nes.ppu.t, skipping.nes.ppu.t);
}

test "UxROM switches PRG banks of a read-only ROM" {
    const rom = buildRom(2, 4, &.{
        0xA9, 0x02, 0x8D, 0x00, 0x80, // LDA #2; STA $8000
        0xAD, 0x00, 0x80, 0x85, 0x00, // LDA $8000; STA $00
        0x4C, 0x0A, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    system.nes.run_one_frame(.draw);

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

    system.nes.run_one_frame(.draw);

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

/// Runs `frame_count` frames and returns the CPU cycles run, net of
/// the cycles the CPU ran ahead of the PPU at the end of the last frame.
fn cpuCyclesOverFrames(program: []const u8, frame_count: u32) !f64 {
    const rom = buildRom(0, 1, program);
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    for (0..frame_count) |_| system.nes.run_one_frame(.draw);
    const cpu_lead_cycles = @as(f64, @floatFromInt(system.nes.cpu_lead_dots)) / dots_per_cpu_cycle;
    return @as(f64, @floatFromInt(system.nes.total_cpu_cycles)) - cpu_lead_cycles;
}

const enable_background = [_]u8{ 0xA9, 0x08, 0x8D, 0x01, 0x20 }; // LDA #$08; STA $2001

test "with rendering enabled the CPU runs 29780.5 cycles per frame" {
    const frame_count = 60;
    const cycles = try cpuCyclesOverFrames(&enable_background ++ [_]u8{
        0x4C, 0x05, 0xC1, // JMP *
    }, frame_count);
    try std.testing.expectApproxEqAbs(frame_count * ntsc_cpu_cycles_per_frame, cycles, 1);
}

test "with repeated OAM DMA the CPU runs 29780.5 cycles per frame" {
    const frame_count = 60;
    const cycles = try cpuCyclesOverFrames(&enable_background ++ [_]u8{
        0xA9, 0x02, 0x8D, 0x14, 0x40, // LDA #$02; STA $4014
        0x4C, 0x05, 0xC1, // JMP $C105
    }, frame_count);
    try std.testing.expectApproxEqAbs(frame_count * ntsc_cpu_cycles_per_frame, cycles, 1);
}

test "with rendering disabled every frame lasts 341 x 262 PPU dots" {
    const frame_count = 60;
    const cycles = try cpuCyclesOverFrames(&.{
        0x4C, 0x00, 0xC1, // JMP *
    }, frame_count);
    try std.testing.expectApproxEqAbs(frame_count * ntsc_cpu_cycles_per_frame_without_rendering, cycles, 1);
}

/// Executes every jump of an idle loop, as a reference for `Nes.runScanline`.
fn runScanlineByInstruction(nes: *Nes(test_harness.HeadlessFrontend)) void {
    const ppu_dots, _ = nes.ppu.progress(.draw);
    while (nes.cpu_lead_dots < ppu_dots) nes.cpu_lead_dots += nes.stepCpu() * dots_per_cpu_cycle;
    nes.cpu_lead_dots -= ppu_dots;
    nes.apu.catchUp(nes.total_cpu_cycles);
}

test "fast-forwarding JMP * gives the same state on every scanline as executing each jump" {
    const program = enable_background ++ [_]u8{
        0xA9, 0x80, 0x8D, 0x00, 0x20, // LDA #$80; STA $2000
        0x4C, 0x0A, 0xC1, // JMP *
        // NMI handler at $C10D. Its duration changes on every frame.
        0xE6, 0x00, // INC $00
        0xA6, 0x00, // LDX $00
        0xE8, // $C111: INX
        0xD0, 0xFD, // BNE $C111
        0xC8, // INY
        0x40, // RTI
    };
    var rom = buildRom(0, 1, &program);
    test_harness.setNmiHandler(&rom, 0xC10D);
    var fast_forwarded: HeadlessNes = undefined;
    try fast_forwarded.init(&rom);
    var reference: HeadlessNes = undefined;
    try reference.init(&rom);

    const frame_count = 300;
    const scanlines_per_frame = 262;
    for (0..frame_count * scanlines_per_frame) |_| {
        _ = fast_forwarded.nes.runScanline(.draw);
        runScanlineByInstruction(&reference.nes);

        try std.testing.expectEqual(reference.nes.total_cpu_cycles, fast_forwarded.nes.total_cpu_cycles);
        try std.testing.expectEqual(reference.nes.cpu_lead_dots, fast_forwarded.nes.cpu_lead_dots);
        inline for (.{ "pc", "a", "x", "y", "s", "status" }) |register| {
            try std.testing.expectEqual(@field(reference.nes.cpu, register), @field(fast_forwarded.nes.cpu, register));
        }
    }
    try std.testing.expectEqualSlices(u8, &reference.nes.internal_ram, &fast_forwarded.nes.internal_ram);
    const nmi_count = fast_forwarded.nes.cpu.y;
    try std.testing.expectEqual(@as(u8, frame_count % 256), nmi_count);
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
