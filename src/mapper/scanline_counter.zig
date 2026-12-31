/// Raises the scanline IRQ of MMC3 and of the mappers with the same counter.
pub const ScanlineCounter = struct {
    value: u8 = 0,
    reload_value: u8 = 0,
    reload_requested: bool = false,
    irq_enabled: bool = false,
    irq: bool = false,

    pub fn transferState(self: *ScanlineCounter, stream: anytype) !void {
        try stream.values(.{ &self.value, &self.reload_value, &self.reload_requested, &self.irq_enabled, &self.irq });
    }

    pub fn disableIrq(self: *ScanlineCounter) void {
        self.irq_enabled = false;
        self.irq = false;
    }

    pub fn clock(self: *ScanlineCounter) void {
        if (self.value == 0 or self.reload_requested) {
            self.value = self.reload_value;
            self.reload_requested = false;
        } else {
            self.value -= 1;
        }
        if (self.value == 0 and self.irq_enabled) self.irq = true;
    }
};
