const std = @import("std");
const Pulse = @import("./apu/pulse.zig");
const Triangle = @import("./apu/triangle.zig");
const Noise = @import("./apu/noise.zig");
const Dmc = @import("./apu/dmc.zig");
const HotFlag = @import("./cpu.zig").HotFlag;
const AudioOutput = @import("./audio_output.zig").AudioOutput;
const ChannelLevels = @import("./sample_window.zig").ChannelLevels;
const SampleWindow = @import("./sample_window.zig").SampleWindow;

const FrameCtrlPayload = packed struct(u8) {
    _padding: u6 = 0,
    disable_frame_interrupt: bool = false,
    sequencer_mode: SequencerMode,
};

const StatusPayload = packed struct(u8) {
    enable_pulse1: bool = false,
    enable_pulse2: bool = false,
    enable_triangle: bool = false,
    enable_noise: bool = false,
    enable_dmc: bool = false,
    _pad: u1 = 0,
    frame_interrupt: bool = false,
    dmc_interrupt: bool = false,
};

const SequencerMode = enum(u1) {
    FourSteps = 0,
    FiveSteps = 1,
};

/// What the frame sequencer clocks at one of its steps. See https://www.nesdev.org/wiki/APU_Frame_Counter
const SequencerStep = struct {
    /// Value of `sequence_tick` at which the step happens.
    tick: u16,
    /// Clocks the envelopes and the triangle linear counter.
    quarter_frame: bool = false,
    /// Clocks the length counters and the sweeps.
    half_frame: bool = false,
    /// Raises the frame IRQ unless inhibited.
    frame_irq: bool = false,
    /// Ends the sequence, which restarts at tick 0.
    last: bool = false,
};

const four_step_sequence = [_]SequencerStep{
    .{ .tick = 7457, .quarter_frame = true },
    .{ .tick = 14915, .quarter_frame = true, .half_frame = true },
    .{ .tick = 22372, .quarter_frame = true },
    .{ .tick = 29830, .quarter_frame = true, .half_frame = true, .frame_irq = true, .last = true },
};

/// Step 4 at 29829 clocks nothing, and the sequence restarts one cycle after its step 5.
const five_step_sequence = [_]SequencerStep{
    .{ .tick = 7457, .quarter_frame = true },
    .{ .tick = 14913, .quarter_frame = true, .half_frame = true },
    .{ .tick = 22371, .quarter_frame = true },
    .{ .tick = 37281, .quarter_frame = true, .half_frame = true },
    .{ .tick = 37282, .last = true },
};

fn sequencerSteps(mode: SequencerMode) []const SequencerStep {
    return switch (mode) {
        .FourSteps => &four_step_sequence,
        .FiveSteps => &five_step_sequence,
    };
}

/// Runs lazily. `catchUp` advances every channel in one batch up to the next sample, frame sequencer step or register write.
pub fn APU(comptime Cpu: type, comptime Bus: type, comptime Frontend: type) type {
    return struct {
        const Self = @This();

        // Stores the number of CPU cycles elapsed in the current sequencer frame.
        // One frame runs for 29'830 or 37'282 CPU cycles for 4-step and 5-step sequence respectively.
        sequence_tick: u16 = 0,

        sequencer_mode: SequencerMode = .FourSteps,
        disable_interrupt: bool = false,
        pulse1: Pulse = .{},
        pulse2: Pulse = .{},
        triangle: Triangle = .{},
        noise: Noise = .{},
        dmc: Dmc = .{},
        /// Frame IRQ flag, reported by bit 6 of `$4015`.
        frame_interrupt: bool = false,

        cpu: *Cpu,
        /// Memory the DMC fetches its sample bytes from, and the sound channels of the cartridge.
        bus: *Bus,
        /// CPU cycle the APU has run up to.
        elapsed_cycles: u64 = 0,
        /// CPU cycle of the next sample or frame sequencer step.
        next_event_cycle: u64 = 0,
        /// Copy of `Cartridge.hasAudio`, which saves a load through the bus and a comparison for every batch. Undefined until
        /// `startSampleWindow`.
        cartridge_has_audio: HotFlag = undefined,
        /// Undefined until `startSampleWindow`.
        sample_window: SampleWindow(Frontend) = undefined,

        /// Starts a sample window at CPU cycle `cycle`, which becomes the cycle the APU has run up to.
        pub fn startSampleWindow(self: *Self, audio: *AudioOutput(Frontend), cycle: u64) void {
            self.elapsed_cycles = cycle;
            self.cartridge_has_audio = if (self.bus.cartridge.hasAudio()) .set else .clear;
            self.sample_window = .init(audio, cycle, .{
                .pulse1 = self.pulse1.getSample(),
                .pulse2 = self.pulse2.getSample(),
                .triangle = self.triangle.getSample(),
                .noise = self.noise.getSample(),
                .dmc = self.dmc.getSample(),
                .cartridge = self.bus.cartridge.audioLevel(),
            });
            self.scheduleNextEvent();
        }

        /// Leaves out the sample window, which depends on the sample rate. A decoded APU needs `startSampleWindow`.
        pub fn transferState(self: *Self, stream: anytype) !void {
            try stream.fields(self, .{
                .sequencer_mode,
                .sequence_tick,
                .disable_interrupt,
                .frame_interrupt,
                .pulse1,
                .pulse2,
                .triangle,
                .noise,
                .dmc,
            });
            const steps = sequencerSteps(self.sequencer_mode);
            try stream.require(self.sequence_tick < steps[steps.len - 1].tick);
        }

        /// Runs the APU up to `cycle`.
        pub fn catchUp(self: *Self, cycle: u64) void {
            while (self.elapsed_cycles < cycle) {
                const batch_end = @min(cycle, self.next_event_cycle);
                self.advanceChannels(@intCast(batch_end - self.elapsed_cycles));
                self.clockSequencer();
                self.scheduleNextEvent();
            }
        }

        /// Applies a CPU write to an APU register at CPU cycle `cycle`.
        pub fn writeRegister(self: *Self, cycle: u64, address: u16, value: u8) void {
            self.catchUp(cycle);
            switch (address) {
                0x4000 => self.pulse1.writeControl(@bitCast(value)),
                0x4001 => self.pulse1.writeSweep(@bitCast(value), .ones_complement),
                0x4002 => self.pulse1.writeTimerLow(value),
                0x4003 => self.pulse1.writeTimerHigh(@bitCast(value)),
                0x4004 => self.pulse2.writeControl(@bitCast(value)),
                0x4005 => self.pulse2.writeSweep(@bitCast(value), .twos_complement),
                0x4006 => self.pulse2.writeTimerLow(value),
                0x4007 => self.pulse2.writeTimerHigh(@bitCast(value)),
                0x4008 => self.triangle.writeControl(@bitCast(value)),
                0x400A => self.triangle.writeTimerLow(value),
                0x400B => self.triangle.writeTimerHigh(@bitCast(value)),
                0x400C => self.noise.writeControl(@bitCast(value)),
                0x400E => self.noise.writeModeAndPeriod(@bitCast(value)),
                0x400F => self.noise.writeLength(@bitCast(value)),
                0x4010 => {
                    self.dmc.writeControl(@bitCast(value));
                    self.updateIrqLine();
                },
                0x4011 => self.dmc.writeOutputLevel(value),
                0x4012 => self.dmc.writeSampleAddress(value),
                0x4013 => self.dmc.writeSampleLength(value),
                0x4015 => self.writeStatus(@bitCast(value)),
                0x4017 => self.writeFrameCounter(@bitCast(value)),
                else => {},
            }
        }

        /// Reads `$4015` at CPU cycle `cycle`, which clears the frame IRQ flag.
        pub fn readStatus(self: *Self, cycle: u64) u8 {
            self.catchUp(cycle);
            const status: StatusPayload = .{
                .enable_pulse1 = self.pulse1.length_counter.isActive(),
                .enable_pulse2 = self.pulse2.length_counter.isActive(),
                .enable_triangle = self.triangle.length_counter.isActive(),
                .enable_noise = self.noise.length_counter.isActive(),
                .enable_dmc = self.dmc.isActive(),
                .frame_interrupt = self.frame_interrupt,
                .dmc_interrupt = self.dmc.interrupt,
            };
            self.frame_interrupt = false;
            self.updateIrqLine();
            return @bitCast(status);
        }

        /// The APU drives the CPU IRQ line while its frame or DMC IRQ flag is set.
        fn updateIrqLine(self: *Self) void {
            self.cpu.set_irq(.apu_irq, @intFromBool(self.frame_interrupt or self.dmc.interrupt));
        }

        fn writeStatus(self: *Self, value: StatusPayload) void {
            self.pulse1.setEnabled(value.enable_pulse1);
            self.pulse2.setEnabled(value.enable_pulse2);
            self.triangle.setEnabled(value.enable_triangle);
            self.noise.setEnabled(value.enable_noise);
            self.dmc.setEnabled(value.enable_dmc, self.bus);
            self.updateIrqLine();
        }

        /// Restarts the sequencer at the write cycle, and in 5-step mode clocks every unit at once.
        fn writeFrameCounter(self: *Self, value: FrameCtrlPayload) void {
            self.sequencer_mode = value.sequencer_mode;
            self.disable_interrupt = value.disable_frame_interrupt;
            if (self.disable_interrupt) {
                self.frame_interrupt = false;
                self.updateIrqLine();
            }
            self.sequence_tick = 0;
            if (self.sequencer_mode == .FiveSteps) {
                self.clockQuarterFrame();
                self.clockHalfFrame();
            }
            self.scheduleNextEvent();
        }

        fn clockQuarterFrame(self: *Self) void {
            self.pulse1.envelope.clock();
            self.pulse2.envelope.clock();
            self.noise.envelope.clock();
            self.triangle.clockLinearCounter();
        }

        fn clockHalfFrame(self: *Self) void {
            self.pulse1.length_counter.clock();
            self.pulse2.length_counter.clock();
            self.pulse1.clockSweep();
            self.pulse2.clockSweep();
            self.triangle.length_counter.clock();
            self.noise.length_counter.clock();
        }

        fn advanceChannels(self: *Self, cycles: u32) void {
            const dmc_interrupt_was_set = self.dmc.interrupt;
            const level_sums: ChannelLevels = .{
                .pulse1 = self.pulse1.advance(cycles),
                .pulse2 = self.pulse2.advance(cycles),
                .triangle = self.triangle.advance(cycles),
                .noise = self.noise.advance(cycles),
                .dmc = self.dmc.advance(cycles, self.bus),
                .cartridge = if (self.cartridge_has_audio.isSet()) self.bus.cartridge.advanceAudio(cycles) else 0,
            };
            if (self.dmc.interrupt != dmc_interrupt_was_set) self.updateIrqLine();
            self.elapsed_cycles += cycles;
            self.sequence_tick += @intCast(cycles);
            self.sample_window.add(self.elapsed_cycles, level_sums);
        }

        fn scheduleNextEvent(self: *Self) void {
            const next_step_tick = for (sequencerSteps(self.sequencer_mode)) |step| {
                if (step.tick > self.sequence_tick) break step.tick;
            } else unreachable;
            const next_step_cycle = self.elapsed_cycles + (next_step_tick - self.sequence_tick);
            self.next_event_cycle = @min(self.sample_window.end_cycle, next_step_cycle);
        }

        fn clockSequencer(self: *Self) void {
            const step = for (sequencerSteps(self.sequencer_mode)) |step| {
                if (step.tick == self.sequence_tick) break step;
            } else return;
            if (step.quarter_frame) self.clockQuarterFrame();
            if (step.half_frame) self.clockHalfFrame();
            if (step.frame_irq and !self.disable_interrupt) {
                self.frame_interrupt = true;
                self.updateIrqLine();
            }
            if (step.last) self.sequence_tick = 0;
        }
    };
}

const test_harness = @import("./test_harness.zig");
const buildRom = test_harness.buildRom;
const HeadlessNes = test_harness.HeadlessNes;
const FrameVideo = @import("./frontend.zig").FrameVideo;

test "a silent APU produces all-zero samples" {
    var system: HeadlessNes = undefined;
    try initIdleSystem(&system);
    for (0..10) |_| system.nes.run_one_frame(.draw, .{});

    const samples = system.frontend.handed_over_samples;
    try std.testing.expect(samples.count > 0);
    try std.testing.expectEqual(0, samples.min);
    try std.testing.expectEqual(0, samples.max);
}

test "a steady pulse tone averages close to 0" {
    const rom = buildRom(0, 1, &.{
        0xA9, 0x01, 0x8D, 0x15, 0x40, // LDA #$01; STA $4015
        0xA9, 0xBF, 0x8D, 0x00, 0x40, // LDA #$BF; STA $4000 (50% duty, constant volume 15)
        0xA9, 0xFD, 0x8D, 0x02, 0x40, // LDA #$FD; STA $4002
        0xA9, 0x08, 0x8D, 0x03, 0x40, // LDA #$08; STA $4003
        0x4C, 0x14, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    for (0..60) |_| system.nes.run_one_frame(.draw, .{});

    const samples = system.frontend.handed_over_samples;
    const peak_to_peak = @as(i64, samples.max) - samples.min;
    const average = @divTrunc(samples.sum, @as(i64, @intCast(samples.count)));
    try std.testing.expect(peak_to_peak > 4000);
    try std.testing.expect(@abs(average) * 100 < peak_to_peak);
}

const idle_rom = buildRom(0, 1, &.{
    0x4C, 0x00, 0xC1, // JMP *
});

fn initIdleSystem(system: *HeadlessNes) !void {
    try system.init(&idle_rom);
}

/// Starts pulse 1 on a constant volume 15 tone with period $7FF, whose output stays high for its first five steps.
fn startHighPulse(apu: anytype, cycle: u64) void {
    apu.writeRegister(cycle, 0x4015, 0x01);
    apu.writeRegister(cycle, 0x4000, 0xDF); // 75% duty, constant volume 15
    apu.writeRegister(cycle, 0x4002, 0xFF);
    apu.writeRegister(cycle, 0x4003, 0x0F); // period $7FF, length index 1
}

/// The default 44.1 kHz sample rate ends the first two sample windows at these cycles.
const first_window_end = 41;
const second_window_end = 82;

/// Silences pulse 1 at `cut_offset` cycles into the second sample window and returns that window's sample.
fn sampleWithVolumeCutAt(cut_offset: u32) !i16 {
    var system: HeadlessNes = undefined;
    try initIdleSystem(&system);
    const apu = &system.nes.apu;
    startHighPulse(apu, 0);
    apu.writeRegister(first_window_end + cut_offset, 0x4000, 0xD0); // constant volume 0
    apu.catchUp(second_window_end);
    const samples = system.audio.pendingSamples();
    try std.testing.expectEqual(2, samples.len);
    return samples[1];
}

test "a register write in the middle of a sample window takes effect at the cycle it was written" {
    var previous_sample = try sampleWithVolumeCutAt(0);
    for (1..second_window_end - first_window_end + 1) |cut_offset| {
        const sample = try sampleWithVolumeCutAt(@intCast(cut_offset));
        try std.testing.expect(sample > previous_sample);
        previous_sample = sample;
    }
}

test "the frame sequencer clocks envelopes, length counters and the frame IRQ at fixed cycles in 4-step mode" {
    var system: HeadlessNes = undefined;
    try initIdleSystem(&system);
    const apu = &system.nes.apu;
    apu.writeRegister(0, 0x4015, 0x01);
    apu.writeRegister(0, 0x4000, 0x80); // 50% duty, decaying envelope with period 0
    apu.writeRegister(0, 0x4003, 0x08); // length index 1 loads 254

    try expectSequencerClocks(&system, .{ .cycle = 0, .decay_level = 0, .length_counter = 254 }, &.{
        .{ .cycle = 7457, .decay_level = 15, .length_counter = 254 },
        .{ .cycle = 14915, .decay_level = 14, .length_counter = 253 },
        .{ .cycle = 22372, .decay_level = 13, .length_counter = 253 },
        .{ .cycle = 29830, .decay_level = 12, .length_counter = 252, .irq = 1 },
        .{ .cycle = 29830 + 7457, .decay_level = 11, .length_counter = 252, .irq = 1 },
        .{ .cycle = 29830 + 14915, .decay_level = 10, .length_counter = 251, .irq = 1 },
    });
}

test "the frame IRQ is up by the end of the scanline that runs past its cycle" {
    var system: HeadlessNes = undefined;
    try initIdleSystem(&system);
    while (system.nes.total_cpu_cycles < 29830) {
        try std.testing.expectEqual(0, system.nes.cpu.interrupt_requests.apu_irq);
        _ = system.nes.runScanline(.draw);
    }
    try std.testing.expectEqual(1, system.nes.cpu.interrupt_requests.apu_irq);
}

test "the APU is caught up at the end of every scanline of drawn and skipped frames" {
    const jmp_cycles = 3;
    const max_scanline_cycles = 341 / 3 + jmp_cycles;
    for ([_]FrameVideo{ .draw, .skip }) |video| {
        var system: HeadlessNes = undefined;
        try initIdleSystem(&system);
        var scanline_count: usize = 0;
        var end_of_frame = false;
        while (!end_of_frame) : (scanline_count += 1) {
            const scanline_start = system.nes.total_cpu_cycles;
            end_of_frame = system.nes.runScanline(video);
            try std.testing.expect(system.nes.total_cpu_cycles - scanline_start <= max_scanline_cycles);
            try std.testing.expectEqual(system.nes.total_cpu_cycles, system.nes.apu.elapsed_cycles);
        }
        try std.testing.expectEqual(262, scanline_count);
    }
}

const SequencerClocks = struct { cycle: u64, decay_level: u4, length_counter: u8, irq: u1 = 0 };

/// Checks the pulse 1 decay level, length counter and IRQ line just before and at each cycle of `expected_after_each_step`.
fn expectSequencerClocks(system: *HeadlessNes, before_first: SequencerClocks, expected_after_each_step: []const SequencerClocks) !void {
    const apu = &system.nes.apu;
    var before = before_first;
    for (expected_after_each_step) |after| {
        apu.catchUp(after.cycle - 1);
        try std.testing.expectEqual(before.decay_level, apu.pulse1.envelope.volume());
        try std.testing.expectEqual(before.length_counter, apu.pulse1.length_counter.count);
        try std.testing.expectEqual(before.irq, system.nes.cpu.interrupt_requests.apu_irq);

        apu.catchUp(after.cycle);
        try std.testing.expectEqual(after.decay_level, apu.pulse1.envelope.volume());
        try std.testing.expectEqual(after.length_counter, apu.pulse1.length_counter.count);
        try std.testing.expectEqual(after.irq, system.nes.cpu.interrupt_requests.apu_irq);
        before = after;
    }
}

test "a $4017 write selects the 5-step sequence, restarts it and clocks every unit at once" {
    var system: HeadlessNes = undefined;
    try initIdleSystem(&system);
    const apu = &system.nes.apu;
    apu.writeRegister(0, 0x4015, 0x01);
    apu.writeRegister(0, 0x4000, 0x80); // 50% duty, decaying envelope with period 0
    apu.writeRegister(0, 0x4003, 0x08); // length index 1 loads 254

    // In the middle of the first 4-step frame, after its first quarter frame clocked the envelope.
    const write_cycle = 10_000;
    apu.catchUp(write_cycle);
    try std.testing.expectEqual(15, apu.pulse1.envelope.volume());
    try std.testing.expectEqual(254, apu.pulse1.length_counter.count);

    apu.writeRegister(write_cycle, 0x4017, 0x80);
    try std.testing.expectEqual(14, apu.pulse1.envelope.volume());
    try std.testing.expectEqual(253, apu.pulse1.length_counter.count);

    try expectSequencerClocks(&system, .{ .cycle = write_cycle, .decay_level = 14, .length_counter = 253 }, &.{
        .{ .cycle = write_cycle + 7457, .decay_level = 13, .length_counter = 253 },
        .{ .cycle = write_cycle + 14913, .decay_level = 12, .length_counter = 252 },
        .{ .cycle = write_cycle + 22371, .decay_level = 11, .length_counter = 252 },
        // Step 4 of the 5-step sequence clocks nothing.
        .{ .cycle = write_cycle + 29829, .decay_level = 11, .length_counter = 252 },
        .{ .cycle = write_cycle + 37281, .decay_level = 10, .length_counter = 251 },
        // The sequence restarts at 37282.
        .{ .cycle = write_cycle + 37282 + 7457, .decay_level = 9, .length_counter = 251 },
        .{ .cycle = write_cycle + 37282 + 14913, .decay_level = 8, .length_counter = 250 },
        .{ .cycle = write_cycle + 37282 + 22371, .decay_level = 7, .length_counter = 250 },
        .{ .cycle = write_cycle + 37282 + 37281, .decay_level = 6, .length_counter = 249 },
    });
}

test "a $4017 write in 4-step mode restarts the sequence without clocking" {
    var system: HeadlessNes = undefined;
    try initIdleSystem(&system);
    const apu = &system.nes.apu;
    apu.writeRegister(0, 0x4015, 0x01);
    apu.writeRegister(0, 0x4000, 0x80);
    apu.writeRegister(0, 0x4003, 0x08);

    const write_cycle = 10_000;
    apu.writeRegister(write_cycle, 0x4017, 0x00);
    try expectSequencerClocks(&system, .{ .cycle = write_cycle, .decay_level = 15, .length_counter = 254 }, &.{
        .{ .cycle = write_cycle + 7457, .decay_level = 14, .length_counter = 254 },
        .{ .cycle = write_cycle + 14915, .decay_level = 13, .length_counter = 253 },
        .{ .cycle = write_cycle + 22372, .decay_level = 12, .length_counter = 253 },
        .{ .cycle = write_cycle + 29830, .decay_level = 11, .length_counter = 252, .irq = 1 },
    });
}

test "the 5-step sequence never raises the frame IRQ" {
    const rom = buildRom(0, 1, &.{
        0xA9, 0x80, 0x8D, 0x17, 0x40, // LDA #$80; STA $4017
        0x4C, 0x05, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    for (0..10) |_| system.nes.run_one_frame(.draw, .{});
    try std.testing.expectEqual(.FiveSteps, system.nes.apu.sequencer_mode);
    try std.testing.expectEqual(0, system.nes.cpu.interrupt_requests.apu_irq);
}

test "the inhibit bit of $4017 keeps the 4-step frame IRQ from being raised" {
    const rom = buildRom(0, 1, &.{
        0xA9, 0x40, 0x8D, 0x17, 0x40, // LDA #$40; STA $4017
        0x4C, 0x05, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    for (0..10) |_| system.nes.run_one_frame(.draw, .{});
    try std.testing.expectEqual(.FourSteps, system.nes.apu.sequencer_mode);
    try std.testing.expectEqual(0, system.nes.cpu.interrupt_requests.apu_irq);
}

test "setting the inhibit bit clears a raised frame IRQ" {
    var system: HeadlessNes = undefined;
    try initIdleSystem(&system);
    const apu = &system.nes.apu;
    apu.catchUp(29830);
    try std.testing.expectEqual(1, system.nes.cpu.interrupt_requests.apu_irq);
    apu.writeRegister(29830, 0x4017, 0x40);
    try std.testing.expectEqual(0, system.nes.cpu.interrupt_requests.apu_irq);
}

test "reading $4015 reports active length counters and the DMC, and clears only the frame IRQ flag" {
    var system: HeadlessNes = undefined;
    try initIdleSystem(&system);
    const apu = &system.nes.apu;
    apu.writeRegister(0, 0x4015, 0x0A); // pulse 2 and noise
    apu.writeRegister(0, 0x4007, 0x08); // length index 1
    apu.writeRegister(0, 0x400F, 0x08);
    apu.writeRegister(0, 0x4010, 0x8F); // IRQ enabled, fastest rate
    apu.writeRegister(0, 0x4013, 0x01); // 17 bytes
    apu.writeRegister(0, 0x4015, 0x1A); // and the DMC
    try std.testing.expectEqual(0x1A, apu.readStatus(0));

    // The DMC fetches its first byte at once and its 17th at the end of its 16th output cycle.
    // Output steps of the fastest rate happen at cycles 1, 55, 109, ...
    const dmc_finish_cycle = 1 + 54 * (8 * 16 - 1);
    try std.testing.expectEqual(0x1A, apu.readStatus(dmc_finish_cycle - 1));
    try std.testing.expectEqual(0, system.nes.cpu.interrupt_requests.apu_irq);
    try std.testing.expectEqual(0x8A, apu.readStatus(dmc_finish_cycle));
    try std.testing.expectEqual(1, system.nes.cpu.interrupt_requests.apu_irq);

    try std.testing.expectEqual(0xCA, apu.readStatus(29830));
    try std.testing.expectEqual(0x8A, apu.readStatus(29830));
    try std.testing.expectEqual(1, system.nes.cpu.interrupt_requests.apu_irq);

    // Writing $4015 clears the DMC IRQ flag.
    apu.writeRegister(29830, 0x4015, 0x0A);
    try std.testing.expectEqual(0x0A, apu.readStatus(29830));
    try std.testing.expectEqual(0, system.nes.cpu.interrupt_requests.apu_irq);
}

const PulseRegisters = struct { control: u16, timer_high: u16, status_bit: u8 };

const pulse_registers = [_]PulseRegisters{
    .{ .control = 0x4000, .timer_high = 0x4003, .status_bit = 0x01 },
    .{ .control = 0x4004, .timer_high = 0x4007, .status_bit = 0x02 },
};

test "disabling a pulse channel through $4015 clears its length counter and ignores loads until it is enabled again" {
    for (pulse_registers) |pulse| {
        var system: HeadlessNes = undefined;
        try initIdleSystem(&system);
        const apu = &system.nes.apu;
        apu.writeRegister(0, pulse.timer_high, 0x08); // length index 1, ignored at power-up
        try std.testing.expectEqual(0, apu.readStatus(0));

        apu.writeRegister(0, 0x4015, pulse.status_bit);
        apu.writeRegister(0, pulse.timer_high, 0x08);
        try std.testing.expectEqual(pulse.status_bit, apu.readStatus(0));

        apu.writeRegister(0, 0x4015, 0x00);
        try std.testing.expectEqual(0, apu.readStatus(0));
        apu.writeRegister(0, pulse.timer_high, 0x08);
        try std.testing.expectEqual(0, apu.readStatus(0));
        apu.writeRegister(0, 0x4015, pulse.status_bit);
        try std.testing.expectEqual(0, apu.readStatus(0));
    }
}

test "a $4015 write leaves the halt flag of a pulse channel unchanged" {
    for (pulse_registers) |pulse| {
        var system: HeadlessNes = undefined;
        try initIdleSystem(&system);
        const apu = &system.nes.apu;
        apu.writeRegister(0, pulse.control, 0x20); // halt
        apu.writeRegister(0, 0x4015, 0x00);
        apu.writeRegister(0, 0x4015, pulse.status_bit);
        apu.writeRegister(0, pulse.timer_high, 0x18); // length index 3 loads 2
        for (0..3) |_| apu.writeRegister(0, 0x4017, 0x80); // clocks a half frame
        try std.testing.expectEqual(pulse.status_bit, apu.readStatus(0));

        apu.writeRegister(0, pulse.control, 0x00);
        apu.writeRegister(0, 0x4015, 0x00);
        apu.writeRegister(0, 0x4015, pulse.status_bit);
        apu.writeRegister(0, pulse.timer_high, 0x18);
        for (0..2) |_| apu.writeRegister(0, 0x4017, 0x80);
        try std.testing.expectEqual(0, apu.readStatus(0));
    }
}

test "a CPU read of $4015 reaches the APU" {
    const rom = buildRom(0, 1, &.{
        0xA9, 0x01, 0x8D, 0x15, 0x40, // LDA #$01; STA $4015
        0xA9, 0x08, 0x8D, 0x03, 0x40, // LDA #$08; STA $4003
        0xAD, 0x15, 0x40, 0x85, 0x00, // LDA $4015; STA $00
        0x4C, 0x0F, 0xC1, // JMP *
    });
    var system: HeadlessNes = undefined;
    try system.init(&rom);
    for (0..20) |_| _ = system.nes.stepCpu();
    try std.testing.expectEqual(0x01, system.nes.internal_ram[0]);
}
