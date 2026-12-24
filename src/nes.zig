const std = @import("std");
const Cartridge = @import("./cartridge.zig").Cartridge;
const PpuMemory = @import("./mapper/ppu_memory.zig").PpuMemory;
const prg_window_size = @import("./mapper/prg_memory.zig").prg_window_size;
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
        /// PPU dots the CPU has run since the start of the current scanline. The excess carries into the next scanline.
        cpu_lead_dots: u32 = 0,

        pub inline fn read_u8(self: *Self, address: u16) u8 {
            return switch (address) {
                0x0000...0x1FFF => self.internal_ram[address & 0x07FF],
                0x2000...0x5FFF => self.readRegister(address),
                0x6000...0xFFFF => self.cartridge.readPrg(address),
            };
        }

        /// `read_u8` for the instruction stream, which is nearly always in PRG-ROM. The other paths are out of line
        /// to keep the instruction handlers small in the 32 KB instruction cache of the ESP32-S3.
        pub inline fn readCode(self: *Self, address: u16) u8 {
            if (address >= 0x6000) return self.cartridge.readPrg(address);
            return self.readCodeOutsidePrgRom(address);
        }

        noinline fn readCodeOutsidePrgRom(self: *Self, address: u16) u8 {
            return self.read_u8(address);
        }

        pub inline fn write_u8(self: *Self, address: u16, value: u8) void {
            switch (address) {
                0x0000...0x1FFF => self.internal_ram[address & 0x07FF] = value,
                else => self.writeRegisterOrMapper(address, value),
            }
        }

        /// Every bus access in the CPU instruction handlers would otherwise hold a copy of the register code.
        noinline fn readRegister(self: *Self, address: u16) u8 {
            return switch (address) {
                0x2000...0x3FFF => self.ppu.read_u8(address),
                0x4015 => self.apu.readStatus(self.total_cpu_cycles),
                0x4016 => self.controller.readController1(),
                0x4017 => self.controller.readController2(),
                else => 0, // TODO: add missing mappings
            };
        }

        /// Out of line for the same reason as `readRegister`.
        noinline fn writeRegisterOrMapper(self: *Self, address: u16, value: u8) void {
            switch (address) {
                0x2000...0x3FFF => self.ppu.write_u8(address, value),
                0x4000...0x4013, 0x4015, 0x4017 => self.apu.writeRegister(self.total_cpu_cycles, address, value),
                0x4014 => {
                    self.ppu.dmaCopy(self.oamDmaSource(value));
                    self.oam_dma_pending = true;
                },
                0x4016 => self.controller.latch(self.frontend.fetchController1()),
                0x6000...0x7FFF => self.cartridge.writePrgRam(address, value),
                0x8000...0xFFFF => {
                    // The DMC fetches the samples that are already due from the banks mapped before the write.
                    self.apu.catchUp(self.total_cpu_cycles);
                    self.cartridge.write_u8(address, value);
                    self.updateMapperIrq();
                },
                else => {},
            }
        }

        pub fn clockScanlineCounter(self: *Self) void {
            self.cartridge.clockScanlineCounter();
            self.updateMapperIrq();
        }

        fn updateMapperIrq(self: *Self) void {
            self.cpu.set_irq(.mapper, @intFromBool(self.cartridge.irq()));
        }

        fn oamDmaSource(self: *const Self, page: u8) [*]const u8 {
            const address = @as(u16, page) << 8;
            return switch (address) {
                0x0000...0x1FFF => self.internal_ram[address & 0x07FF ..].ptr,
                0x2000...0x5FFF => @panic("OAM DMA from registers is not supported"),
                0x6000...0xFFFF => self.cartridge.prgWindow(address)[address % prg_window_size ..].ptr,
            };
        }

        pub inline fn ppuMemory(self: *Self) *PpuMemory {
            return &self.cartridge.ppu_memory;
        }

        /// Initializes in place because components keep pointers into `self`.
        pub fn init(self: *Self, frontend: *Frontend, cartridge: Cartridge, audio: AudioOutput) void {
            self.* = .{
                .frontend = frontend,
                .cpu = Cpu{ .bus = self, .status = .{ .interrupt_disable = 1 } },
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
            const last_step = while (true) {
                const step = self.ppu.progress(video);
                self.runCpuUntil(step.end_dot);
                if (step.completes != .nothing) break step;
            };
            self.cpu_lead_dots -= last_step.end_dot;
            // The CPU takes an APU IRQ up to one scanline late, which avoids a check for it between scanlines.
            self.apu.catchUp(self.total_cpu_cycles);
            return last_step.completes == .frame;
        }

        /// Runs whole instructions until the CPU reaches `end_dot` of the current scanline.
        fn runCpuUntil(self: *Self, end_dot: u32) void {
            while (self.cpu_lead_dots < end_dot) {
                if (self.cpu.isIdle()) return self.repeatJumpUntil(end_dot);
                self.cpu_lead_dots += self.stepCpu() * dots_per_cpu_cycle;
            }
        }

        /// Adds the time of the whole jumps that an idle CPU executes to reach `end_dot`.
        fn repeatJumpUntil(self: *Self, end_dot: u32) void {
            const dots_per_jump = CPU.absolute_jmp_cycles * dots_per_cpu_cycle;
            const jumps = std.math.divCeil(u32, end_dot - self.cpu_lead_dots, dots_per_jump) catch unreachable;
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
    var rom = buildRom(2, 4, &.{
        0xA9, 0x02, 0x8D, 0x00, 0x80, // LDA #2; STA $8000
        0xAD, 0x00, 0x80, 0x85, 0x00, // LDA $8000; STA $00
        0xAD, 0x00, 0xA0, 0x85, 0x01, // LDA $A000; STA $01
        0xAD, 0x00, 0xC0, 0x85, 0x02, // LDA $C000; STA $02
        0x4C, 0x14, 0xC1, // JMP *
    });
    const bank_2 = test_harness.prgBank(&rom, 2);
    bank_2[0x2000] = 0x5A;
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    system.nes.run_one_frame(.draw);

    try std.testing.expectEqualSlices(u8, &.{ 2, 0x5A, 3 }, system.nes.internal_ram[0..3]);
}

test "PRG-RAM of MMC3 is writable, readable and a source of OAM DMA" {
    const rom = buildRom(4, 2, &.{
        0xA9, 0x5A, 0x8D, 0x03, 0x7F, // LDA #$5A; STA $7F03
        0xAD, 0x03, 0x7F, 0x85, 0x00, // LDA $7F03; STA $00
        0xA9, 0x7F, 0x8D, 0x14, 0x40, // LDA #$7F; STA $4014
        0x4C, 0x0F, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    for (0..6) |_| _ = system.nes.stepCpu();

    try std.testing.expectEqual(0x5A, system.nes.internal_ram[0]);
    try std.testing.expectEqual(0x5A, std.mem.asBytes(&system.nes.ppu.oam)[3]);
}

/// Requests an MMC3 IRQ after 20 scanlines, then idles at `mmc3_irq_idle_address`.
const mmc3_irq_program = enable_background ++ [_]u8{
    0xA9, 0x40, 0x8D, 0x17, 0x40, // LDA #$40; STA $4017 (inhibits the APU frame IRQ)
    0xA9, 0x14, 0x8D, 0x00, 0xC0, // LDA #20; STA $C000
    0x8D, 0x01, 0xC0, // STA $C001
    0x8D, 0x01, 0xE0, // STA $E001
    0x58, // CLI
    0x4C, 0x16, 0xC1, // JMP *
    // IRQ handler at `mmc3_irq_handler_address`
    0xE6, 0x00, // INC $00
    0x8D, 0x00, 0xE0, // STA $E000
    0x40, // RTI
};
const mmc3_irq_idle_address = 0xC116;
const mmc3_irq_handler_address = 0xC119;

test "the scanline IRQ of MMC3 interrupts the idle CPU once and returns to it" {
    var rom = buildRom(4, 2, &mmc3_irq_program);
    test_harness.setIrqHandler(&rom, mmc3_irq_handler_address);
    for ([_]FrameVideo{ .draw, .skip }) |video| {
        var system: HeadlessNes = undefined;
        try system.init(&rom);

        // The pre-render scanline clocks the counter first, so the 21st clock is in scanline 19.
        const scanlines_before_irq = 1 + 19;
        for (0..scanlines_before_irq) |_| _ = system.nes.runScanline(video);
        try std.testing.expectEqual(0, system.nes.internal_ram[0]);
        _ = system.nes.runScanline(video);
        try std.testing.expectEqual(1, system.nes.internal_ram[0]);

        system.nes.run_one_frame(video);
        system.nes.run_one_frame(video);
        try std.testing.expectEqual(1, system.nes.internal_ram[0]);
        try std.testing.expectEqual(mmc3_irq_idle_address, system.nes.cpu.pc);
    }
}

test "the CPU ignores the IRQ line while its interrupt disable flag is set" {
    var program = mmc3_irq_program;
    const cli_offset = 0x15;
    program[cli_offset] = 0x78; // SEI
    var rom = buildRom(4, 2, &program);
    test_harness.setIrqHandler(&rom, mmc3_irq_handler_address);
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    system.nes.run_one_frame(.draw);

    try std.testing.expectEqual(1, system.nes.cpu.irq_sources.mapper);
    try std.testing.expectEqual(0, system.nes.internal_ram[0]);
}

test "OAM DMA copies from the selected UxROM bank" {
    var rom = buildRom(2, 4, &.{
        0xA9, 0x02, 0x8D, 0x00, 0x80, // LDA #2; STA $8000
        0xA9, 0xA1, 0x8D, 0x14, 0x40, // LDA #$A1; STA $4014
        0x4C, 0x0A, 0xC1, // JMP *
    });
    const sprites = test_harness.prgBank(&rom, 2)[0x2100..0x2200];
    for (sprites, 0..) |*byte, index| byte.* = @intCast(index);
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    for (0..4) |_| _ = system.nes.stepCpu();

    try std.testing.expectEqualSlices(u8, sprites, std.mem.asBytes(&system.nes.ppu.oam));
}

test "the DMC fetches samples that are already due from the bank mapped before a mapper write" {
    var rom = buildRom(4, 2, &.{});
    // MMC3 maps the 8 KB bank 2 at $C000 until the write to $8000 swaps it with bank 0.
    @memset(test_harness.prgBank(&rom, 1)[0..0x2000], 0xFF);
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    const nes = &system.nes;
    nes.write_u8(0x4010, 0x0F); // 54 cycles per bit
    nes.write_u8(0x4011, 0);
    nes.write_u8(0x4012, 0x00); // $C000
    nes.write_u8(0x4013, 0x01); // 17 bytes
    nes.write_u8(0x4015, 0x10);

    // The first output cycle is silent. Then every set bit of four bytes raises the level by 2.
    nes.total_cpu_cycles += 5 * 8 * 54;
    nes.write_u8(0x8000, 0x40);

    try std.testing.expectEqual(4 * 8 * 2, nes.apu.dmc.output);
}

test "16 KB NROM mirrors its bank, and $6000-$7FFF reads the last 8 KB" {
    const rom = buildRom(0, 1, &.{
        0xAD, 0x00, 0x81, 0x85, 0x00, // LDA $8100; STA $00
        0xAD, 0xFD, 0xBF, 0x85, 0x01, // LDA $BFFD; STA $01
        0xAD, 0xFD, 0x7F, 0x85, 0x02, // LDA $7FFD; STA $02
        0x4C, 0x0F, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    system.nes.run_one_frame(.draw);

    const reset_vector_high = test_harness.program_address >> 8;
    try std.testing.expectEqualSlices(u8, &.{ 0xAD, reset_vector_high, reset_vector_high }, system.nes.internal_ram[0..3]);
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

test "the CPU executes code in RAM" {
    const rom = buildRom(0, 1, &.{
        0xA9, 0xE8, 0x85, 0x10, // LDA #$E8; STA $10 (INX)
        0xA9, 0x60, 0x85, 0x11, // LDA #$60; STA $11 (RTS)
        0x20, 0x10, 0x00, // JSR $0010
        0x4C, 0x0B, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    system.nes.run_one_frame(.draw);

    try std.testing.expectEqual(@as(u8, 1), system.nes.cpu.x);
    try std.testing.expect(system.nes.cpu.isIdle());
}

test "the dummy read of an indexed access that crosses a page reaches the PPU register" {
    const rom = buildRom(0, 1, &.{
        0xA2, 0x10, // LDX #$10
        0xBD, 0xF7, 0x20, // LDA $20F7,X reads $2007, then its mirror $2107
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    for (0..2) |_| _ = system.nes.stepCpu();

    try std.testing.expectEqual(@as(u16, 2), @as(u16, @bitCast(system.nes.ppu.v)));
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
    const last_step = while (true) {
        const step = nes.ppu.progress(.draw);
        while (nes.cpu_lead_dots < step.end_dot) nes.cpu_lead_dots += nes.stepCpu() * dots_per_cpu_cycle;
        if (step.completes != .nothing) break step;
    };
    nes.cpu_lead_dots -= last_step.end_dot;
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

test "enabling NMI twice during VBlank runs the NMI handler once" {
    var rom = buildRom(0, 1, &.{
        // About 28300 cycles, which end in the VBlank of the first frame.
        0xA0, 0x16, // LDY #22
        0xCA, // $C102: DEX
        0xD0, 0xFD, // BNE $C102
        0x88, // DEY
        0xD0, 0xFA, // BNE $C102
        0xA9, 0x80, // LDA #$80
        0x8D, 0x00, 0x20, // STA $2000
        0x8D, 0x00, 0x20, // STA $2000
        0x4C, 0x10, 0xC1, // JMP *
        // NMI handler at $C113.
        0xE6, 0x00, // INC $00
        0x40, // RTI
    });
    test_harness.setNmiHandler(&rom, 0xC113);
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    system.nes.run_one_frame(.draw);

    try std.testing.expect(system.nes.cpu.isIdle());
    try std.testing.expectEqual(1, system.nes.internal_ram[0]);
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
