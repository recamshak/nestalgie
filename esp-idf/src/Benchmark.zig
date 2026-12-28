//! Headless benchmark enabled by `CONFIG_NESTALGIE_BENCHMARK`. It runs Super Mario Bros. without the LCD and I2S,
//! so that transfers and audio pacing do not affect the cycle counts, and prints the report for `benchmark.py`.
const std = @import("std");
const nestalgie = @import("nestalgie");
const idf = @import("idf.zig");
const Lcd = @import("Lcd.zig");
const rgb565 = @import("rgb565.zig");
const c = idf.c;

pub const enabled = @hasDecl(c, "CONFIG_NESTALGIE_BENCHMARK");

const target_fps = 60;
const frame_budget_cycles = c.CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ * 1_000_000 / target_fps;
const report_interval_ticks = c.CONFIG_FREERTOS_HZ;

const Scenario = struct {
    name: [:0]const u8,
    input: Input,
    video: nestalgie.FrameVideo,
    first_measured_frame: u32,
    measured_frames: u32,
};

const Input = enum { none, smb_script };

/// The attract mode demo plays from frame 510 to 1628 without input. `smb_input_script` is in gameplay from
/// frame 250 until about frame 2800.
const scenarios = [_]Scenario{
    .{ .name = "demo drawn", .input = .none, .video = .draw, .first_measured_frame = 600, .measured_frames = 1000 },
    .{ .name = "demo skipped", .input = .none, .video = .skip, .first_measured_frame = 600, .measured_frames = 1000 },
    .{ .name = "gameplay drawn", .input = .smb_script, .video = .draw, .first_measured_frame = 250, .measured_frames = 2150 },
};

const FrameCosts = struct {
    total_cycles: u64 = 0,
    worst_cycles: u32 = 0,
    frames_over_budget: u32 = 0,

    fn add(self: *FrameCosts, cycles: u32) void {
        self.total_cycles += cycles;
        self.worst_cycles = @max(self.worst_cycles, cycles);
        self.frames_over_budget += @intFromBool(cycles > frame_budget_cycles);
    }
};

const HeadlessFrontend = struct {
    pub const visible_scanline_range = Lcd.visible_scanline_range;

    palette: [64]u16 = rgb565.palette,
    scanline: [256]u16 = undefined,
    audio_buffer: [c.CONFIG_NESTALGIE_AUDIO_BUFFER_SAMPLES]i16 = undefined,
    input: Input,
    frame: u32 = 0,

    pub fn beginScanline(self: *HeadlessFrontend, _: u8) *[256]u16 {
        return &self.scanline;
    }

    pub fn endScanline(_: *HeadlessFrontend, _: u8) void {}

    pub fn swapAudioBuffer(_: *HeadlessFrontend, filled: []i16) []i16 {
        return filled;
    }

    pub fn fetchController1(self: *HeadlessFrontend) ?nestalgie.Controller.Status {
        return self.buttons();
    }

    fn buttons(self: *const HeadlessFrontend) nestalgie.Controller.Status {
        return switch (self.input) {
            .none => .{},
            .smb_script => nestalgie.smb_input_script.controller1(self.frame),
        };
    }

    pub fn pollInput(_: *HeadlessFrontend) nestalgie.LoopControl {
        return .keep_running;
    }

    pub fn drawNextFrame(_: *HeadlessFrontend) bool {
        return true;
    }

    pub fn presentFrame(_: *HeadlessFrontend) void {}
};

var frontend: HeadlessFrontend = undefined;
var cartridge_memory: nestalgie.Cartridge.Memory = undefined;
var audio: nestalgie.AudioOutput(HeadlessFrontend) = undefined;
var nes: nestalgie.Nes.Nes(HeadlessFrontend) = undefined;

/// Repeats the report, so `benchmark.py` can open the console at any time.
pub fn run(rom: []const u8) noreturn {
    var costs: [scenarios.len]FrameCosts = undefined;
    for (scenarios, &costs) |scenario, *scenario_costs| {
        std.log.info("measuring {s}", .{scenario.name});
        scenario_costs.* = measure(rom, scenario);
    }
    while (true) {
        printReport(&costs);
        c.vTaskDelay(report_interval_ticks);
    }
}

fn measure(rom: []const u8, scenario: Scenario) FrameCosts {
    frontend = .{ .input = scenario.input };
    cartridge_memory = .{};
    const cartridge = nestalgie.Cartridge.load(rom, &cartridge_memory) catch |err|
        std.debug.panic("cannot load the ROM: {t}", .{err});
    audio = .init(&frontend, c.CONFIG_NESTALGIE_AUDIO_SAMPLE_RATE, &frontend.audio_buffer);
    nes.init(&frontend, cartridge, &audio);

    while (frontend.frame < scenario.first_measured_frame) : (frontend.frame += 1) nes.run_one_frame(.skip, frontend.buttons());

    var costs: FrameCosts = .{};
    const end_frame = scenario.first_measured_frame + scenario.measured_frames;
    while (frontend.frame < end_frame) : (frontend.frame += 1) {
        const buttons = frontend.buttons();
        const start = cycleCount();
        nes.run_one_frame(scenario.video, buttons);
        costs.add(cycleCount() -% start);
    }
    return costs;
}

fn printReport(costs: *const [scenarios.len]FrameCosts) void {
    _ = c.printf("bench begin\n");
    _ = c.printf("bench %-16s%12s%12s%14s%8s\n", "scenario", "avg kcycles", "max kcycles", "over budget", "frames");
    for (scenarios, costs) |scenario, scenario_costs| {
        _ = c.printf(
            "bench %-16s%12lu%12lu%14lu%8lu\n",
            scenario.name.ptr,
            @as(c_ulong, @intCast(scenario_costs.total_cycles / scenario.measured_frames / 1000)),
            @as(c_ulong, scenario_costs.worst_cycles / 1000),
            @as(c_ulong, scenario_costs.frames_over_budget),
            @as(c_ulong, scenario.measured_frames),
        );
    }
    _ = c.printf("bench end\n");
}

/// `esp_cpu_get_cycle_count` is an inline C function that translate-c cannot translate.
inline fn cycleCount() u32 {
    return asm volatile ("rsr.ccount %[cycles]"
        : [cycles] "=r" (-> u32),
    );
}
