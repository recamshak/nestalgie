//! https://www.nesdev.org/wiki/VRC_IRQ
const std = @import("std");

/// Counts up on every CPU cycle, or on about every scanline by dividing the PPU dots that the CPU cycles last. Raises its
/// IRQ when it overflows.
pub const VrcIrq = struct {
    const dots_per_cpu_cycle = 3;
    const dots_per_scanline = 341;

    const Control = packed struct(u8) {
        enabled_after_acknowledge: bool,
        enabled: bool,
        cycle_mode: bool,
        _pad: u5,
    };

    reload_value: u8 = 0,
    counter: u8 = 0,
    /// Dots since the last count in scanline mode.
    prescaler_dots: u16 = 0,
    enabled: bool = false,
    enabled_after_acknowledge: bool = false,
    cycle_mode: bool = false,
    irq: bool = false,

    pub fn transferState(self: *VrcIrq, stream: anytype) !void {
        try stream.values(.{
            &self.reload_value,
            &self.counter,
            &self.prescaler_dots,
            &self.enabled,
            &self.enabled_after_acknowledge,
            &self.cycle_mode,
            &self.irq,
        });
        try stream.require(self.prescaler_dots < dots_per_scanline);
    }

    pub fn writeControl(self: *VrcIrq, value: u8) void {
        const control: Control = @bitCast(value);
        self.enabled = control.enabled;
        self.enabled_after_acknowledge = control.enabled_after_acknowledge;
        self.cycle_mode = control.cycle_mode;
        self.irq = false;
        if (self.enabled) {
            self.counter = self.reload_value;
            self.prescaler_dots = 0;
        }
    }

    pub fn acknowledge(self: *VrcIrq) void {
        self.enabled = self.enabled_after_acknowledge;
        self.irq = false;
    }

    pub fn runCpuCycles(self: *VrcIrq, cycles: u32) void {
        if (!self.enabled) return;
        if (self.cycle_mode) return self.count(cycles);
        const dots = self.prescaler_dots + cycles * dots_per_cpu_cycle;
        self.prescaler_dots = @intCast(dots % dots_per_scanline);
        self.count(dots / dots_per_scanline);
    }

    fn count(self: *VrcIrq, counts: u32) void {
        const counts_until_overflow = self.countsUntilOverflow();
        if (counts < counts_until_overflow) {
            self.counter += @intCast(counts);
            return;
        }
        self.irq = true;
        const counts_per_period = 256 - @as(u32, self.reload_value);
        self.counter = self.reload_value + @as(u8, @intCast((counts - counts_until_overflow) % counts_per_period));
    }

    /// Always positive. Null while the counter is stopped.
    pub fn cyclesUntilOverflow(self: *const VrcIrq) ?u32 {
        if (!self.enabled) return null;
        if (self.cycle_mode) return self.countsUntilOverflow();
        const dots = self.countsUntilOverflow() * dots_per_scanline - self.prescaler_dots;
        return std.math.divCeil(u32, dots, dots_per_cpu_cycle) catch unreachable;
    }

    fn countsUntilOverflow(self: *const VrcIrq) u32 {
        return 256 - @as(u32, self.counter);
    }
};
