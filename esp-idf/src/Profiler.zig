//! Sampling profiler enabled by `CONFIG_NESTALGIE_PROFILER`. An `esp_timer` ISR records the backtrace of the
//! task it interrupts into one of two batches, and the emulator task prints the other batch once full, for
//! `profiler.py`. Sampling pauses while a batch prints, so printing never shows in the profile and the emulator
//! timeline stays covered without gaps. Time in interrupt handlers and on CPU1 is not sampled, and code that runs
//! with interrupts masked shows at the instruction that unmasks them.
//!
//! Console lines, with addresses in hex:
//! - `prof batch <mean rate in Hz> <ticks skipped while printing> <ticks dropped with both batches full>`
//! - `prof sample <task name> <interrupted PC> <call site>...`, innermost frame first.
const std = @import("std");
const idf = @import("idf.zig");
const c = idf.c;

pub const enabled = @hasDecl(c, "CONFIG_NESTALGIE_PROFILER");

const sample_rate_hz = c.CONFIG_NESTALGIE_PROFILER_SAMPLE_RATE_HZ;
const max_depth = c.CONFIG_NESTALGIE_PROFILER_BACKTRACE_DEPTH;
const batch_len = c.CONFIG_NESTALGIE_PROFILER_BATCH_SAMPLES;
const mean_interval_us: u32 = std.time.us_per_s / sample_rate_hz;

comptime {
    if (enabled) {
        // The timer ISR samples only the core it runs on.
        if (!@hasDecl(c, "CONFIG_ESP_TIMER_ISR_AFFINITY_CPU0") or !@hasDecl(c, "CONFIG_ESP_MAIN_TASK_AFFINITY_CPU0"))
            @compileError("the profiler needs the esp_timer ISR and the main task on CPU0");
        // A level 1 interrupt only ever interrupts a task, whose frame `recordInterruptedTask` reads.
        if (c.CONFIG_ESP_TIMER_INTERRUPT_LEVEL != 1)
            @compileError("the profiler needs the esp_timer ISR at interrupt level 1");
    }
}

const Sample = struct {
    task: c.TaskHandle_t,
    depth: u8,
    addresses: [max_depth]u32,
};

var batches: [2][batch_len]Sample = undefined;
/// Owned by the ISR, except that the emulator task reads `filling` while `full_batch_waiting` is set.
var filling: u1 = 0;
var filled: u32 = 0;
/// Set by the ISR when `batches[filling ^ 1]` is full. Cleared by the emulator task once it printed that batch.
var full_batch_waiting: std.atomic.Value(bool) = .init(false);
var printing: std.atomic.Value(bool) = .init(false);
/// The task never interrupts the ISR, so the ISR increments them with a load and a store.
var ticks_skipped_while_printing: std.atomic.Value(u32) = .init(0);
var ticks_dropped: std.atomic.Value(u32) = .init(0);
var timer: c.esp_timer_handle_t = null;
var jitter_state: u32 = 0x9e3779b9;

pub fn start() idf.Error!void {
    const args: c.esp_timer_create_args_t = .{
        .callback = onTimer,
        .dispatch_method = c.ESP_TIMER_ISR,
        .name = "profiler",
    };
    try idf.check(c.esp_timer_create(&args, &timer));
    try idf.check(c.esp_timer_start_once(timer, mean_interval_us));
    std.log.info("profiling at {d} Hz, {d} frames deep, {d} samples per batch", .{ sample_rate_hz, max_depth, batch_len });
}

pub fn printFullBatch() void {
    if (!full_batch_waiting.load(.acquire)) return;
    printing.store(true, .monotonic);
    _ = c.printf(
        "prof batch %u %lu %lu\n",
        @as(c_uint, sample_rate_hz),
        @as(c_ulong, ticks_skipped_while_printing.swap(0, .monotonic)),
        @as(c_ulong, ticks_dropped.swap(0, .monotonic)),
    );
    for (&batches[filling ^ 1]) |*sample| printSample(sample);
    full_batch_waiting.store(false, .release);
    printing.store(false, .monotonic);
}

fn printSample(sample: *const Sample) void {
    var line: [max_depth * 9 + 64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    writer.print("prof sample {s}", .{std.mem.span(c.pcTaskGetName(sample.task))}) catch unreachable;
    for (sample.addresses[0..sample.depth]) |address| writer.print(" {x:0>8}", .{address}) catch unreachable;
    _ = c.printf("%.*s\n", @as(c_int, @intCast(writer.end)), &line);
}

/// Runs from IRAM so that sampling never evicts emulator code from the flash cache.
fn onTimer(_: ?*anyopaque) linksection(".iram1.nestalgie_profiler") callconv(.c) void {
    _ = c.esp_timer_start_once(timer, nextIntervalUs());
    if (printing.load(.monotonic)) return increment(&ticks_skipped_while_printing);
    if (filled == batch_len) {
        if (full_batch_waiting.load(.monotonic)) return increment(&ticks_dropped);
        full_batch_waiting.store(true, .release);
        filling ^= 1;
        filled = 0;
    }
    recordInterruptedTask(&batches[filling][filled]);
    filled += 1;
}

inline fn increment(counter: *std.atomic.Value(u32)) void {
    counter.store(counter.load(.monotonic) +% 1, .monotonic);
}

/// `_frxt_int_enter` spills the register windows of the interrupted task and stores its stack pointer, which
/// points at its `XtExcFrame`, in `pxTopOfStack`. FreeRTOS keeps that field first in the TCB.
inline fn recordInterruptedTask(sample: *Sample) void {
    const task = c.xTaskGetCurrentTaskHandle();
    const exception_frame: *const c.XtExcFrame = @as(*const *const c.XtExcFrame, @ptrCast(@alignCast(task.?))).*;
    var frame: c.esp_backtrace_frame_t = .{
        .pc = @bitCast(exception_frame.pc),
        .sp = @bitCast(exception_frame.a1),
        .next_pc = @bitCast(exception_frame.a0),
        .exc_frame = null,
    };
    sample.task = task;
    sample.addresses[0] = frame.pc;
    var depth: u8 = 1;
    if (c.esp_stack_ptr_is_sane(frame.sp)) {
        while (depth < max_depth and frame.next_pc != 0 and c.esp_backtrace_get_next_frame(&frame)) : (depth += 1) {
            sample.addresses[depth] = @call(.always_inline, c.esp_cpu_process_stack_pc, .{frame.pc});
        }
    }
    sample.depth = depth;
}

/// Uniform in [mean / 2, 3 × mean / 2), from xorshift32.
inline fn nextIntervalUs() u64 {
    jitter_state ^= jitter_state << 13;
    jitter_state ^= jitter_state >> 17;
    jitter_state ^= jitter_state << 5;
    return mean_interval_us / 2 + jitter_state % mean_interval_us;
}
