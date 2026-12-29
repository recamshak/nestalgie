//! Volume envelope shared by the pulse and noise channels. See https://www.nesdev.org/wiki/APU_Envelope
pub const Envelope = struct {
    /// Low six bits of `$4000`, `$4004` and `$400C`.
    pub const Control = packed struct(u6) {
        volume_or_period: u4 = 0,
        constant_volume: bool = false,
        loop: bool = false,
    };

    control: Control = .{ .constant_volume = true },
    start: bool = false,
    divider: u4 = 0,
    decay_level: u4 = 0,

    pub fn transferState(self: *Envelope, stream: anytype) !void {
        try stream.values(.{ &self.control, &self.start, &self.divider, &self.decay_level });
    }

    pub fn clock(self: *Envelope) void {
        if (self.start) {
            self.start = false;
            self.decay_level = 15;
            self.divider = self.control.volume_or_period;
        } else if (self.divider > 0) {
            self.divider -= 1;
        } else {
            self.divider = self.control.volume_or_period;
            if (self.decay_level > 0) {
                self.decay_level -= 1;
            } else if (self.control.loop) {
                self.decay_level = 15;
            }
        }
    }

    pub fn restart(self: *Envelope) void {
        self.start = true;
    }

    pub fn volume(self: *const Envelope) u4 {
        return if (self.control.constant_volume) self.control.volume_or_period else self.decay_level;
    }
};
