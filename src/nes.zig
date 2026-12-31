const std = @import("std");
const Cartridge = @import("./cartridge.zig").Cartridge;
const PpuMemory = @import("./mapper/ppu_memory.zig").PpuMemory;
const prg_window_size = @import("./mapper/prg_memory.zig").prg_window_size;
const prg_windows_start = @import("./mapper/prg_memory.zig").prg_windows_start;
const CPU = @import("./cpu.zig");
const PPU = @import("./ppu.zig").PPU;
const dots_per_cpu_cycle = @import("./ppu.zig").dots_per_cpu_cycle;
const scanline_counter_dot = @import("./ppu.zig").scanline_counter_dot;
const APU = @import("./apu.zig").APU;
const AudioOutput = @import("./audio_output.zig").AudioOutput;
const Controller = @import("./controller.zig");
const frontend_contract = @import("./frontend.zig");
const FrameVideo = frontend_contract.FrameVideo;
const save_file = @import("./save_file.zig");
const state_stream = @import("./state_stream.zig");

const oam_dma_cycles: u32 = 513;
/// A store with absolute addressing writes in its last cycle. The IRQ counter of a mapper treats every register write like
/// one, so it starts up to 3 cycles early after an instruction with another addressing mode or a read-modify-write one.
const absolute_store_cycles = 4;
const internal_ram_len = 2048;
/// An instruction takes up to 8 cycles, plus an OAM DMA that starts on an odd cycle.
const max_cpu_lead_dots = (8 + oam_dma_cycles + 1) * dots_per_cpu_cycle;

pub fn Nes(comptime Frontend: type) type {
    comptime frontend_contract.assertValid(Frontend);
    return struct {
        const Self = @This();
        const Cpu = CPU.Nes6502(Self);
        const Ppu = PPU(Self, Cpu, Frontend);
        const Apu = APU(Cpu, Self, Frontend);

        /// The state that a save has to validate. The field names match those of `Self`, see `transferRegisters`.
        const Registers = struct {
            cpu: Cpu,
            ppu: Ppu,
            apu: Apu,
            controller: Controller = .{},
            cartridge: Cartridge,
            total_cpu_cycles: u64 = 0,
            cpu_lead_dots: u32 = 0,
        };

        frontend: *Frontend,
        cpu: Cpu,
        ppu: Ppu,
        apu: Apu,
        controller: Controller,
        cartridge: Cartridge,
        internal_ram: [internal_ram_len]u8 = @splat(0),
        /// Copy of an instruction whose bytes are not adjacent in memory.
        split_instruction: [CPU.max_instruction_length]u8 = undefined,
        /// Set by an instruction after which `runCpuBatch` has to stop. A single flag saves a check per instruction.
        batch_end_requested: CPU.HotFlag = .clear,
        /// Only set together with `batch_end_requested`.
        oam_dma_pending: bool = false,
        /// Excludes `batch_cycles`.
        total_cpu_cycles: u64 = 0,
        /// CPU cycles that `runCpuBatch` has run and not yet added to `total_cpu_cycles`. Counting them in 32 bits saves
        /// a 64-bit addition in memory for every instruction.
        batch_cycles: u32 = 0,
        /// CPU cycles of the current batch that the mapper has counted.
        mapper_batch_cycles: u32 = 0,
        /// PPU dots the CPU has run since the start of the current scanline. The excess carries into the next scanline.
        cpu_lead_dots: u32 = 0,

        pub inline fn read_u8(self: *Self, address: u16) u8 {
            return switch (address) {
                0x0000...0x1FFF => self.internal_ram[address & 0x07FF],
                0x2000...0x5FFF => self.readRegister(address),
                0x6000...0xFFFF => self.cartridge.readPrg(address),
            };
        }

        /// The instruction at `address`, up to its longest length. The pointer is valid until the next call.
        /// The code is nearly always in PRG-ROM. The other paths are out of line to keep the CPU small.
        pub inline fn instructionAt(self: *Self, address: u16) [*]const u8 {
            const offset = address % prg_window_size;
            if (address >= prg_windows_start and offset <= prg_window_size - CPU.max_instruction_length) {
                return self.cartridge.prgWindow(address)[offset..].ptr;
            }
            return self.instructionOutsidePrgWindow(address);
        }

        /// Code in RAM is only copied at the end of a mirror, because `JSR` can overwrite its own operand in the stack.
        noinline fn instructionOutsidePrgWindow(self: *Self, address: u16) [*]const u8 {
            const ram_offset = address % self.internal_ram.len;
            if (address < 0x2000 and ram_offset <= self.internal_ram.len - CPU.max_instruction_length) {
                return self.internal_ram[ram_offset..].ptr;
            }
            for (&self.split_instruction, 0..) |*byte, offset| byte.* = self.read_u8(address +% @as(u16, @intCast(offset)));
            return &self.split_instruction;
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
                0x4015 => self.apu.readStatus(self.currentCycle()),
                0x4016 => self.controller.readController1(),
                0x4017 => self.controller.readController2(),
                else => 0, // TODO: add missing mappings
            };
        }

        /// Out of line for the same reason as `readRegister`.
        noinline fn writeRegisterOrMapper(self: *Self, address: u16, value: u8) void {
            switch (address) {
                0x2000...0x3FFF => self.ppu.write_u8(address, value),
                0x4000...0x4013, 0x4015, 0x4017 => self.apu.writeRegister(self.currentCycle(), address, value),
                0x4014 => {
                    self.ppu.dmaCopy(self.oamDmaSource(value));
                    self.oam_dma_pending = true;
                    self.batch_end_requested = .set;
                },
                0x4016 => self.controller.latch(),
                0x6000...0x7FFF => self.cartridge.writePrgRam(address, value),
                0x8000...0xFFFF => {
                    // The DMC fetches the samples that are already due from the banks mapped before the write, and the sound
                    // channels of the cartridge run up to the write.
                    self.apu.catchUp(self.currentCycle());
                    self.runMapperUntil(self.batch_cycles + absolute_store_cycles);
                    self.cartridge.write_u8(address, value);
                    self.updateMapperIrq();
                    // The write can change the cycle of the next IRQ.
                    if (self.cartridge.cyclesUntilIrq() != null) self.batch_end_requested = .set;
                },
                else => {},
            }
        }

        /// The PPU calls this at `scanline_counter_dot` of every scanline that fetches patterns, once the CPU has reached that
        /// dot.
        pub fn clockScanlineCounter(self: *Self) void {
            self.cartridge.clockScanlineCounter((self.cpu_lead_dots - scanline_counter_dot) / dots_per_cpu_cycle);
            self.updateMapperIrq();
        }

        /// Runs a mapper that counts CPU cycles up to a cycle of the current batch.
        inline fn runMapperUntil(self: *Self, batch_cycles: u32) void {
            if (!self.cartridge.countsCpuCycles()) return;
            self.cartridge.runCpuCycles(batch_cycles - self.mapper_batch_cycles);
            self.mapper_batch_cycles = batch_cycles;
            self.updateMapperIrq();
        }

        fn updateMapperIrq(self: *Self) void {
            self.cpu.set_irq(.mapper_irq, @intFromBool(self.cartridge.irq()));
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

        /// Starts the game from a cold start, with blank cartridge RAM. Initializes in place because components keep
        /// pointers into `self`. The game writes its samples to `audio`, after those it already holds.
        pub fn init(self: *Self, frontend: *Frontend, cartridge: Cartridge, audio: *AudioOutput(Frontend)) void {
            self.initWithRegisters(frontend, audio, self.powerOnRegisters(frontend, cartridge));
            self.cartridge.clearMemories();
            const pc_lo = @as(u16, self.read_u8(0xfffc));
            const pc_hi = @as(u16, self.read_u8(0xfffd));
            self.cpu.pc = (pc_hi << 8) | pc_lo;
        }

        /// Reads nothing from `self`.
        fn powerOnRegisters(self: *Self, frontend: *Frontend, cartridge: Cartridge) Registers {
            return .{
                .cpu = .{ .bus = self, .status = .{ .interrupt_disable = 1 } },
                .ppu = .{ .cpu = &self.cpu, .frontend = frontend, .bus = self },
                .apu = .{ .cpu = &self.cpu, .bus = self },
                .cartridge = cartridge,
            };
        }

        /// Installs the cartridge before the sample window reads the levels of the channels.
        fn initWithRegisters(self: *Self, frontend: *Frontend, audio: *AudioOutput(Frontend), registers: Registers) void {
            self.* = .{
                .frontend = frontend,
                .cpu = registers.cpu,
                .ppu = registers.ppu,
                .apu = registers.apu,
                .controller = registers.controller,
                .cartridge = registers.cartridge,
                .total_cpu_cycles = registers.total_cpu_cycles,
                .cpu_lead_dots = registers.cpu_lead_dots,
            };
            self.apu.startSampleWindow(audio, self.total_cpu_cycles);
        }

        /// Length of every save of a game with this mapper.
        pub fn saveLen(mapper: Cartridge.MapperName) usize {
            return switch (mapper) {
                inline else => |comptime_mapper| comptime save_file.state_offset + stateLen(comptime_mapper),
            };
        }

        /// Transfers the state of a blank system, because the length does not depend on any value.
        fn stateLen(comptime mapper: Cartridge.MapperName) usize {
            @setEvalBranchQuota(100_000);
            var cartridge_memory: Cartridge.Memory = undefined;
            var audio: AudioOutput(Frontend) = .{ .frontend = undefined, .sample_rate = 44_100, .buffer = &.{} };
            var nes: Self = undefined;
            const cartridge: Cartridge = .withoutRom(mapper, &cartridge_memory);
            nes.initWithRegisters(undefined, &audio, nes.powerOnRegisters(undefined, cartridge));
            var counter: state_stream.LengthCounter = .{ .bytes = {} };
            nes.transferState(&counter) catch |err| switch (err) {};
            return counter.position;
        }

        /// Writes a save of the game to `bytes`, which has the length `saveLen`. It must run between two frames. `rom` is the
        /// image of the cartridge.
        pub fn save(self: *Self, rom: []const u8, screenshot: *const save_file.Screenshot, bytes: []u8) void {
            std.debug.assert(self.ppu.isBetweenFrames());
            std.debug.assert(self.apu.elapsed_cycles == self.total_cpu_cycles);
            std.debug.assert(bytes.len == saveLen(self.cartridge.mapper));
            const state = bytes[save_file.state_offset..];
            @memset(state, 0);
            var encoder: state_stream.Encoder = .{ .bytes = state };
            self.transferState(&encoder) catch |err| switch (err) {};
            std.debug.assert(encoder.position == state.len);
            save_file.seal(bytes, rom, screenshot);
        }

        /// Like `init`, but continues the game from a save. `rom` is the image of `cartridge`. On failure, neither `self` nor
        /// the memory of the cartridge changes, so that the game they hold can continue.
        pub fn initFromSave(
            self: *Self,
            frontend: *Frontend,
            cartridge: Cartridge,
            audio: *AudioOutput(Frontend),
            rom: []const u8,
            bytes: []const u8,
        ) save_file.LoadError!void {
            const state = try save_file.open(bytes, .{ .rom_crc32 = save_file.romCrc32(rom), .save_len = saveLen(cartridge.mapper) });
            var decoder: state_stream.Decoder = .{ .bytes = state };
            var registers = self.powerOnRegisters(frontend, cartridge);
            try transferRegisters(&registers, &decoder);

            self.initWithRegisters(frontend, audio, registers);
            self.transferMemories(&decoder);
        }

        pub fn recordStateLayout(self: *Self, recorder: *state_stream.LayoutRecorder) void {
            self.transferState(recorder) catch |err| switch (err) {};
        }

        /// Not for the decoder, which has to validate the registers before it changes `self`.
        fn transferState(self: *Self, stream: anytype) !void {
            comptime std.debug.assert(!@TypeOf(stream.*).is_decoder);
            try transferRegisters(self, stream);
            self.transferMemories(stream);
        }

        /// `registers` points to a `Registers` or to a `Self`.
        fn transferRegisters(registers: anytype, stream: anytype) !void {
            try stream.fields(registers, .{
                .total_cpu_cycles,
                .cpu_lead_dots,
                .cpu,
                .ppu,
                .apu,
                .controller,
                .cartridge,
            });
            // The upper half of the range leaves room to count on without an overflow.
            try stream.require(registers.total_cpu_cycles <= std.math.maxInt(u64) / 2);
            try stream.require(registers.cpu_lead_dots <= max_cpu_lead_dots);
        }

        fn transferMemories(self: *Self, stream: anytype) void {
            stream.memory("internal_ram", internal_ram_len, &self.internal_ram);
            self.cartridge.transferMemories(stream);
        }

        /// The main loop of frontends that run a single game. `Frontend.swapAudioBuffer` paces it,
        /// and `Frontend.drawNextFrame` decides which frames are drawn. A missing controller reads as no button down.
        pub fn run(self: *Self) void {
            while (self.frontend.pollInput() == .keep_running) {
                self.runFrontendFrame(self.frontend.fetchController1() orelse .{});
            }
        }

        /// Runs one frame, drawn and presented only if the frontend is ready for it. See `run_one_frame` for `buttons`.
        pub fn runFrontendFrame(self: *Self, buttons: Controller.Status) void {
            if (self.frontend.drawNextFrame()) {
                self.run_one_frame(.draw, buttons);
                self.frontend.presentFrame();
            } else {
                self.run_one_frame(.skip, buttons);
            }
        }

        /// Runs one frame with no button down. Its picture goes to `screenshot` and not to the frontend.
        pub fn captureFrame(self: *Self, screenshot: *save_file.Screenshot) void {
            self.ppu.screenshot = screenshot;
            defer self.ppu.screenshot = null;
            self.run_one_frame(.capture, .{});
        }

        /// A caller uses `captureFrame` instead of `.capture`, which needs a screenshot to write to. A skipped frame writes no pixels. Its audio and CPU-visible state are the same as a drawn frame.
        /// Every `$4016` write of the frame latches `buttons`.
        pub fn run_one_frame(self: *Self, video: FrameVideo, buttons: Controller.Status) void {
            self.controller.controller1 = buttons;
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

        /// CPU cycle at which the current instruction started. APU register writes take effect at this cycle.
        fn currentCycle(self: *const Self) u64 {
            return self.total_cpu_cycles + self.batch_cycles;
        }

        /// Runs whole instructions until the CPU reaches `end_dot` of the current scanline.
        fn runCpuUntil(self: *Self, end_dot: u32) void {
            while (self.cpu_lead_dots < end_dot) {
                const cycles_until_end = std.math.divCeil(u32, end_dot - self.cpu_lead_dots, dots_per_cpu_cycle) catch unreachable;
                const cycles = self.runCpuBatch(@min(cycles_until_end, self.cyclesUntilMapperIrq()));
                self.endBatch(cycles);
                self.cpu_lead_dots += cycles * dots_per_cpu_cycle;
            }
        }

        /// The largest integer when no IRQ is due, see `Cartridge.cyclesUntilIrq`.
        inline fn cyclesUntilMapperIrq(self: *Self) u32 {
            return self.cartridge.cyclesUntilIrq() orelse std.math.maxInt(u32);
        }

        /// Runs whole instructions for at least `min_cycles`, or up to one that requests the end of the batch. Returns the
        /// CPU cycles taken. Inlined into its caller, the loop runs out of registers on Xtensa.
        noinline fn runCpuBatch(self: *Self, min_cycles: u32) u32 {
            var cycles: u32 = 0;
            while (cycles < min_cycles) {
                self.batch_cycles = cycles;
                cycles += if (self.cpu.isIdle()) repeatedJumpCycles(min_cycles - cycles) else self.cpu.execute_next_op();
                if (self.batch_end_requested.isSet()) {
                    cycles += self.finishRequestedBatchEnd(cycles);
                    break;
                }
            }
            return cycles;
        }

        inline fn endBatch(self: *Self, cycles: u32) void {
            self.runMapperUntil(cycles);
            self.mapper_batch_cycles = 0;
            self.batch_cycles = 0;
            self.total_cpu_cycles += cycles;
        }

        /// The cycles of the whole jumps that an idle CPU executes in at least `min_cycles`.
        fn repeatedJumpCycles(min_cycles: u32) u32 {
            const jumps = std.math.divCeil(u32, min_cycles, CPU.absolute_jmp_cycles) catch unreachable;
            return jumps * CPU.absolute_jmp_cycles;
        }

        /// Executes one instruction, plus the OAM DMA it triggers, and returns the CPU cycles taken.
        pub fn stepCpu(self: *Self) u32 {
            var cycles = self.cpu.execute_next_op();
            if (self.batch_end_requested.isSet()) cycles += self.finishRequestedBatchEnd(cycles);
            self.endBatch(cycles);
            return cycles;
        }

        /// Runs the OAM DMA if the last instruction started one, and returns its CPU cycles. `cycles` are those of the
        /// batch so far.
        noinline fn finishRequestedBatchEnd(self: *Self, cycles: u32) u32 {
            self.batch_end_requested = .clear;
            if (!self.oam_dma_pending) return 0;
            self.oam_dma_pending = false;
            // The DMA waits one extra cycle to start on an even (get) cycle.
            const starts_on_odd_cycle = (self.total_cpu_cycles + cycles) % 2 == 1;
            return oam_dma_cycles + @intFromBool(starts_on_odd_cycle);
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
    system.frontend.frames_before_stop = 1;

    system.nes.run();

    try std.testing.expectEqual(@as(u8, 0x41), system.nes.internal_ram[0]);
    try std.testing.expectEqual(@as(u8, 0x40), system.nes.internal_ram[1]);
    try std.testing.expect(system.producedSampleCount() > 700);
}

test "the main loop reads the controller once and presents one frame per input poll until the frontend stops it" {
    const rom = buildRom(0, 1, &enable_background ++ [_]u8{
        0x8D, 0x16, 0x40, // $C105: STA $4016
        0x4C, 0x05, 0xC1, // JMP $C105
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    system.frontend.frames_before_stop = 3;

    system.nes.run();

    try std.testing.expectEqual(@as(usize, 3), system.frontend.presented_frames);
    try std.testing.expectEqual(@as(usize, 4), system.frontend.input_polls);
    try std.testing.expectEqual(@as(usize, 3), system.frontend.controller_reads);
    try std.testing.expectApproxEqAbs(3 * ntsc_cpu_cycles_per_frame, @as(f64, @floatFromInt(system.nes.total_cpu_cycles)), 10);
}

test "the main loop draws only the frames the frontend is ready for" {
    const rom = buildRom(0, 1, &test_harness.vblank_paced_tone);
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
    const rom = buildRom(0, 1, &test_harness.vblank_paced_tone);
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
    try drawn.expectSameAudio(&skipping);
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

    system.nes.run_one_frame(.draw, .{});

    try std.testing.expectEqualSlices(u8, &.{ 2, 0x5A, 3 }, system.nes.internal_ram[0..3]);
}

test "PRG-RAM of MMC1, MMC3, VRC2b and VRC6a is writable, readable and a source of OAM DMA" {
    inline for (.{ 1, 4, 23, 24 }) |mapper| {
        const rom = buildRom(mapper, 1, &.{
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

        system.nes.run_one_frame(video, .{});
        system.nes.run_one_frame(video, .{});
        try std.testing.expectEqual(1, system.nes.internal_ram[0]);
        try std.testing.expectEqual(mmc3_irq_idle_address, system.nes.cpu.pc);
    }
}

test "the scanline IRQ of TC0690 comes late in the scanline in which the counter reaches 256" {
    const idle_address = 0xC116;
    const handler_address = 0xC119;
    var rom = buildRom(48, 2, &enable_background ++ [_]u8{
        0xA9, 0x40, 0x8D, 0x17, 0x40, // LDA #$40; STA $4017 (inhibits the APU frame IRQ)
        0xA9, 0xEC, 0x8D, 0x00, 0xC0, // LDA #236; STA $C000
        0x8D, 0x01, 0xC0, // STA $C001
        0x8D, 0x02, 0xC0, // STA $C002
        0x58, // CLI
        0x4C, 0x16, 0xC1, // JMP *
        // IRQ handler
        0xE6, 0x00, // INC $00
        0x8D, 0x03, 0xC0, // STA $C003
        0x40, // RTI
    });
    test_harness.setIrqHandler(&rom, handler_address);
    for ([_]FrameVideo{ .draw, .skip }) |video| {
        var system: HeadlessNes = undefined;
        try system.init(&rom);

        // The pre-render scanline clocks the counter first, so the 20th clock is in scanline 18.
        const scanlines_before_irq = 1 + 18;
        for (0..scanlines_before_irq) |_| _ = system.nes.runScanline(video);
        try std.testing.expectEqual(idle_address, system.nes.cpu.pc);
        // The delay leaves time to enter the handler before the next scanline, but not to run its first instruction.
        _ = system.nes.runScanline(video);
        try std.testing.expectEqual(handler_address, system.nes.cpu.pc);

        system.nes.run_one_frame(video, .{});
        system.nes.run_one_frame(video, .{});
        try std.testing.expectEqual(1, system.nes.internal_ram[0]);
        try std.testing.expectEqual(idle_address, system.nes.cpu.pc);
    }
}

const nop = 0xEA;

test "the CPU takes the IRQ of TC0690 at the first instruction boundary 22 cycles after the PPU clocks the counter" {
    const every_scanline = 0xFF;
    const start = enable_background ++ [_]u8{
        0xA9, every_scanline, 0x8D, 0x00, 0xC0, // LDA #every_scanline; STA $C000
        0x8D, 0x02, 0xC0, // STA $C002
        0x58, // CLI
    };
    const start_cycles = 6 + 6 + 4 + 2;
    const sta_4014 = [_]u8{ 0x8D, 0x14, 0x40 };
    const acknowledge_and_enable = [_]u8{ 0x8D, 0x03, 0xC0, 0x8D, 0x02, 0xC0 }; // STA $C003; STA $C002
    const switch_bank = [_]u8{ 0x8D, 0x00, 0x80 }; // STA $8000
    const inc_absolute_x = [_]u8{ 0xFE, 0x00, 0x03 }; // INC $0300,X
    const jump_to_itself_after_start = [_]u8{ 0x4C, (test_harness.program_address + start.len) & 0xFF, test_harness.program_address >> 8 };
    const sei = [_]u8{0x78};
    const cli = [_]u8{0x58};

    // The PPU clocks the counter at dot 260 of the pre-render scanline, which is in cycle 86, and the IRQ is due 22 cycles
    // later, at dot 326 in cycle 108. In scanline 0, the clock is in cycle 200 and the IRQ is due in cycle 222.
    const cases = [_]struct { code: []const u8, irq_cycle: u64 }{
        .{ .code = &.{}, .irq_cycle = 110 },
        .{ .code = &jump_to_itself_after_start, .irq_cycle = 111 },
        // The CPU is 6 cycles past the dot of the clock.
        .{ .code = &(nopsUntil(start_cycles, 86) ++ inc_absolute_x), .irq_cycle = 109 },
        // The DMA lasts from before the clock to after the delay.
        .{ .code = &(nopsUntil(start_cycles, 78) ++ sta_4014), .irq_cycle = 78 + 4 + 513 },
        // The DMA starts during the delay and outlasts it.
        .{ .code = &(nopsUntil(start_cycles, 90) ++ sta_4014), .irq_cycle = 90 + 4 + 513 },
        .{ .code = &(nopsUntil(start_cycles, 90) ++ switch_bank), .irq_cycle = 110 },
        .{ .code = &(nopsUntil(start_cycles, 90) ++ acknowledge_and_enable), .irq_cycle = 224 },
        // The acknowledge is in progress when the delay ends.
        .{ .code = &(nopsUntil(start_cycles, 106) ++ acknowledge_and_enable), .irq_cycle = 224 },
        // The CPU ignores the IRQ until the counter is clocked again, which does not start another delay.
        .{ .code = &(sei ++ nopsUntil(start_cycles + 2, 202) ++ cli), .irq_cycle = 204 },
    };
    for (cases) |case| {
        var program: [start.len + 256]u8 = @splat(nop);
        program[0..start.len].* = start;
        @memcpy(program[start.len..][0..case.code.len], case.code);
        try std.testing.expectEqual(case.irq_cycle, try irqCycle(48, &program));
    }
}

fn nopsUntil(comptime start_cycle: usize, comptime end_cycle: usize) [(end_cycle - start_cycle) / 2]u8 {
    return @splat(nop);
}

/// Starts the IRQ counter of VRC6a. The CPU cycle `vrc6a_irq_start_cycle` is the first one that it counts.
fn vrc6aIrqStart(reload_value: u8, control: u8) [11]u8 {
    return .{
        0xA9, reload_value, 0x8D, 0x00, 0xF0, // LDA #reload_value; STA $F000
        0xA9, control, 0x8D, 0x01, 0xF0, // LDA #control; STA $F001
        0x58, // CLI
    };
}
const vrc6a_irq_start_cycle = 2 + 4 + 2 + 4;
const vrc6a_irq_code_address = test_harness.program_address + 11;

/// Code at `vrc6a_irq_code_address`.
const vrc6a_irq_idle_loop = [_]u8{ 0x4C, vrc6a_irq_code_address & 0xFF, vrc6a_irq_code_address >> 8 }; // JMP *

const VrcIrqMode = enum(u8) { scanline = 0b000, cycle = 0b100 };

/// Runs `program` until the first IRQ and returns the CPU cycle at which the CPU takes it.
fn irqCycle(comptime mapper_id: u8, program: []const u8) !u64 {
    const handler_address = 0xE000;
    var rom = buildRom(mapper_id, 1, program);
    const prg_rom = test_harness.prgBank(&rom, 0);
    @memset(prg_rom[handler_address % prg_rom.len ..][0..0x1000], nop);
    test_harness.setIrqHandler(&rom, handler_address);
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    while (system.nes.cpu.pc < handler_address) _ = system.nes.runScanline(.draw);
    const nop_cycles = 2;
    const interrupt_entry_cycles = 7;
    return system.nes.total_cpu_cycles - nop_cycles * (system.nes.cpu.pc - handler_address) - interrupt_entry_cycles;
}

test "the CPU takes the IRQ of VRC6a at the first instruction boundary after the counter overflows" {
    const nops: [512]u8 = @splat(nop);
    const oam_dma = [_]u8{ 0x8D, 0x14, 0x40, 0x4C, (vrc6a_irq_code_address + 3) & 0xFF, vrc6a_irq_code_address >> 8 }; // STA $4014; JMP *
    const code_cycle = vrc6a_irq_start_cycle + 2;

    const cases = [_]struct { mode: VrcIrqMode, reload_value: u8, code: []const u8, irq_cycle: u64 }{
        // Due after 16 cycles, exactly at a boundary between two `NOP`.
        .{ .mode = .cycle, .reload_value = 0xF0, .code = &nops, .irq_cycle = vrc6a_irq_start_cycle + 16 },
        .{ .mode = .cycle, .reload_value = 0xEF, .code = &nops, .irq_cycle = vrc6a_irq_start_cycle + 18 },
        .{ .mode = .cycle, .reload_value = 0x00, .code = &nops, .irq_cycle = vrc6a_irq_start_cycle + 256 },
        .{ .mode = .cycle, .reload_value = 0xF0, .code = &vrc6a_irq_idle_loop, .irq_cycle = code_cycle + 5 * 3 },
        // 341 dots last 113 2/3 cycles, and 3 × 341 dots last 341 cycles.
        .{ .mode = .scanline, .reload_value = 0xFF, .code = &nops, .irq_cycle = vrc6a_irq_start_cycle + 114 },
        .{ .mode = .scanline, .reload_value = 0xFD, .code = &nops, .irq_cycle = vrc6a_irq_start_cycle + 342 },
        .{ .mode = .scanline, .reload_value = 0xFD, .code = &vrc6a_irq_idle_loop, .irq_cycle = code_cycle + 113 * 3 },
        // Due after 341 cycles, during the DMA.
        .{ .mode = .scanline, .reload_value = 0xFD, .code = &oam_dma, .irq_cycle = code_cycle + 4 + 513 },
        // Due after 682 cycles, of which the DMA takes 513.
        .{ .mode = .scanline, .reload_value = 0xFA, .code = &oam_dma, .irq_cycle = code_cycle + 4 + 513 + 55 * 3 },
    };
    for (cases) |case| {
        var program: [vrc6aIrqStart(0, 0).len + nops.len]u8 = undefined;
        const irq_start = vrc6aIrqStart(case.reload_value, 0b010 | @backingInt(case.mode));
        program[0..irq_start.len].* = irq_start;
        @memcpy(program[irq_start.len..][0..case.code.len], case.code);
        try std.testing.expectEqual(case.irq_cycle, try irqCycle(24, program[0 .. irq_start.len + case.code.len]));
    }
}

test "an acknowledge of the VRC6a IRQ keeps the counter running only if bit 0 of the control register is set" {
    const handler = [_]u8{
        0xE6, 0x00, // INC $00
        0x8D, 0x02, 0xF0, // STA $F002
        0x40, // RTI
    };
    const cases = [_]struct { control: u8, irqs: u8 }{ .{ .control = 0b010, .irqs = 1 }, .{ .control = 0b011, .irqs = 20 } };
    for (cases) |case| {
        const reload_value = 256 - 10;
        var rom = buildRom(24, 1, &(vrc6aIrqStart(reload_value, case.control) ++ vrc6a_irq_idle_loop ++ handler));
        test_harness.setIrqHandler(&rom, vrc6a_irq_code_address + vrc6a_irq_idle_loop.len);
        var system: HeadlessNes = undefined;
        try system.init(&rom);

        for (0..205) |_| _ = system.nes.runScanline(.draw);

        try std.testing.expectEqual(case.irqs, system.nes.internal_ram[0]);
        try std.testing.expect(system.nes.cpu.isIdle());
    }
}

test "a write to the VRC6a IRQ control register acknowledges the IRQ and restarts the counter" {
    const nops: [10]u8 = @splat(nop);
    const rom = buildRom(24, 1, &([_]u8{
        0xA9, 0xF0, 0x8D, 0x00, 0xF0, // LDA #$F0; STA $F000
        0xA9, 0x06, 0x8D, 0x01, 0xF0, // LDA #$06; STA $F001
    } ++ nops ++ [_]u8{ 0x8D, 0x01, 0xF0 } ++ nops)); // STA $F001
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    const nes = &system.nes;

    for (0..4 + nops.len) |_| _ = nes.stepCpu();
    try std.testing.expectEqual(1, nes.cpu.interrupt_requests.mapper_irq);
    _ = nes.stepCpu();
    for (0..16 / 2) |_| {
        try std.testing.expectEqual(0, nes.cpu.interrupt_requests.mapper_irq);
        _ = nes.stepCpu();
    }
    try std.testing.expectEqual(1, nes.cpu.interrupt_requests.mapper_irq);
}

test "the CPU ignores the IRQ line while its interrupt disable flag is set" {
    var program = mmc3_irq_program;
    const cli_offset = 0x15;
    program[cli_offset] = 0x78; // SEI
    var rom = buildRom(4, 2, &program);
    test_harness.setIrqHandler(&rom, mmc3_irq_handler_address);
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    system.nes.run_one_frame(.draw, .{});

    try std.testing.expectEqual(1, system.nes.cpu.interrupt_requests.mapper_irq);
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

/// Keeps both VRC6 pulses at volume 15.
fn startVrc6Tone(nes: anytype) void {
    for ([_]u16{ 0x9000, 0xA000 }) |control_register| {
        nes.write_u8(control_register, 0x8F);
        nes.write_u8(control_register + 2, 0x80);
    }
}

test "a write to a VRC6 sound register takes effect at its CPU cycle" {
    const rom = buildRom(24, 1, &.{});
    // The default 44.1 kHz sample rate ends the first two sample windows at the cycles 41 and 82.
    const first_window_end = 41;
    const window_cycles = 41;
    var full_sample: i32 = undefined;
    for (0..window_cycles + 1) |silent_cycles| {
        var system: HeadlessNes = undefined;
        try system.init(&rom);
        system.nes.total_cpu_cycles = first_window_end + silent_cycles;
        startVrc6Tone(&system.nes);
        system.nes.apu.catchUp(first_window_end + window_cycles);

        const samples = system.audio.pendingSamples();
        try std.testing.expectEqual(2, samples.len);
        try std.testing.expectEqual(0, samples[0]);
        if (silent_cycles == 0) full_sample = samples[1];
        const cycles_at_level: i32 = @intCast(window_cycles - silent_cycles);
        try std.testing.expectEqual(@divTrunc(full_sample * cycles_at_level, window_cycles), samples[1]);
    }
    try std.testing.expect(full_sample > 0);
}

test "a sample window that starts while VRC6 channels hold their level gives samples of exactly 0" {
    const rom = buildRom(24, 1, &.{ 0x4C, 0x00, 0xC1 }); // JMP *
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    startVrc6Tone(&system.nes);
    system.nes.apu.startSampleWindow(&system.audio, 0);
    system.nes.run_one_frame(.draw, .{});

    try std.testing.expect(system.frontend.handed_over_samples.count > 0);
    try std.testing.expectEqual(0, system.frontend.handed_over_samples.min);
    try std.testing.expectEqual(0, system.frontend.handed_over_samples.max);
}

test "loading a game with another mapper leaves no VRC6 sound" {
    const vrc6a_rom = buildRom(24, 1, &.{ 0x4C, 0x00, 0xC1 }); // JMP *
    const nrom_rom = buildRom(0, 1, &.{ 0x4C, 0x00, 0xC1 }); // JMP *
    var system: HeadlessNes = undefined;
    try system.init(&vrc6a_rom);
    startVrc6Tone(&system.nes);
    system.nes.run_one_frame(.draw, .{});
    try std.testing.expect(system.frontend.handed_over_samples.max > 0);

    system.frontend.handed_over_samples = .{};
    system.audio.fill = 0;
    system.nes.init(&system.frontend, try Cartridge.load(&nrom_rom, &system.cartridge_memory), &system.audio);
    for (0..2) |_| system.nes.run_one_frame(.draw, .{});

    try std.testing.expect(system.frontend.handed_over_samples.count > 0);
    try std.testing.expectEqual(0, system.frontend.handed_over_samples.min);
    try std.testing.expectEqual(0, system.frontend.handed_over_samples.max);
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

    system.nes.run_one_frame(.draw, .{});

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

    system.nes.run_one_frame(.draw, .{});

    try std.testing.expectEqual(@as(u8, 0x5A), system.cartridge_memory.chr_ram[0]);
}

test "a cold start finds the cartridge RAM of the previous game blank" {
    const rom = buildRom(4, 1, &.{ 0x4C, 0x00, 0xC1 }); // JMP *
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    const memory = &system.cartridge_memory;
    @memset(std.mem.asBytes(memory), 0x5A);

    system.nes.init(&system.frontend, try Cartridge.load(&rom, memory), &system.audio);

    try std.testing.expect(std.mem.allEqual(u8, &memory.chr_ram, 0));
    try std.testing.expect(std.mem.allEqual(u8, &memory.vram, 0));
    try std.testing.expect(std.mem.allEqual(u8, &memory.prg_ram, 0));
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

    system.nes.run_one_frame(.draw, .{});

    try std.testing.expectEqual(@as(u8, 1), system.nes.cpu.x);
    try std.testing.expect(system.nes.cpu.isIdle());
}

test "an instruction spans two PRG windows whose banks are not adjacent" {
    var rom = buildRom(4, 4, &.{
        0xA9, 0x06, 0x8D, 0x00, 0x80, // LDA #6; STA $8000
        0xA9, 0x04, 0x8D, 0x01, 0x80, // LDA #4; STA $8001 (maps the 8 KB bank 4 at $8000)
        0x4C, 0xFF, 0x9F, // JMP $9FFF
    });
    const bank_4 = test_harness.prgBank(&rom, 2)[0..0x2000];
    bank_4[0x1FFF] = 0xA9; // LDA #
    const bank_1 = test_harness.prgBank(&rom, 0)[0x2000..];
    bank_1[0] = 0x5A;
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    for (0..6) |_| _ = system.nes.stepCpu();

    try std.testing.expectEqual(0x5A, system.nes.cpu.a);
    try std.testing.expectEqual(0xA001, system.nes.cpu.pc);
}

const ntsc_cpu_cycles_per_frame = 29780.5;
const ntsc_cpu_cycles_per_frame_without_rendering = 341.0 * 262.0 / @as(f64, dots_per_cpu_cycle);

/// Runs `frame_count` frames and returns the CPU cycles run, net of
/// the cycles the CPU ran ahead of the PPU at the end of the last frame.
fn cpuCyclesOverFrames(program: []const u8, frame_count: u32) !f64 {
    const rom = buildRom(0, 1, program);
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    for (0..frame_count) |_| system.nes.run_one_frame(.draw, .{});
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
        0x8D, 0x14, 0x40, // STA $4014 with A = $80
        0xAE, 0x15, 0x40, 0x86, 0x01, // LDX $4015; STX $01
        0x8C, 0x11, 0x40, // STY $4011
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
    try reference.expectSameAudio(&fast_forwarded);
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

    system.nes.run_one_frame(.draw, .{});

    try std.testing.expect(system.nes.cpu.isIdle());
    try std.testing.expectEqual(1, system.nes.internal_ram[0]);
}

test "polling $2002 sees the start of VBlank although the NMI handler clears the flag, and no NMI is lost" {
    var rom = buildRom(0, 1, &.{
        0xA9, 0x80, 0x8D, 0x00, 0x20, // LDA #$80; STA $2000
        0xAD, 0x02, 0x20, // $C105: LDA $2002
        0x10, 0xFB, // BPL $C105
        0xE6, 0x01, // INC $01
        0x4C, 0x05, 0xC1, // JMP $C105
        // NMI handler at $C10F.
        0xE6, 0x00, // INC $00
        0x2C, 0x02, 0x20, // BIT $2002
        0x40, // RTI
    });
    test_harness.setNmiHandler(&rom, 0xC10F);
    var system: HeadlessNes = undefined;
    try system.init(&rom);

    const frame_count = 60;
    for (0..frame_count) |_| system.nes.run_one_frame(.draw, .{});

    const nmi_count, const polled_vblank_count = system.nes.internal_ram[0..2].*;
    try std.testing.expectEqual(frame_count, nmi_count);
    try std.testing.expect(polled_vblank_count > 0);
    try std.testing.expect(polled_vblank_count < frame_count);
}

test "entering the handler of an NMI or of an IRQ takes 7 CPU cycles" {
    const handler_address = 0xC200;
    var rom = buildRom(0, 1, &.{0x58}); // CLI
    test_harness.setNmiHandler(&rom, handler_address);
    test_harness.setIrqHandler(&rom, handler_address);
    for ([_]enum { nmi, irq }{ .nmi, .irq }) |interrupt| {
        var system: HeadlessNes = undefined;
        try system.init(&rom);
        _ = system.nes.stepCpu();
        switch (interrupt) {
            .nmi => system.nes.cpu.set_nmi(1),
            .irq => system.nes.cpu.set_irq(.mapper_irq, 1),
        }

        try std.testing.expectEqual(7, system.nes.stepCpu());
        try std.testing.expectEqual(handler_address, system.nes.cpu.pc);
    }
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
