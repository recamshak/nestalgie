//! MAX98357A on an I2S channel in standard Philips mode, 16-bit mono.
//! The DMA buffers are cleared once sent, so an underrun plays silence.
const std = @import("std");
const idf = @import("idf.zig");
const c = idf.c;

const Audio = @This();

pub const Buffer = [c.CONFIG_NESTALGIE_AUDIO_BUFFER_SAMPLES]i16;

const mclk_multiple: u32 = c.I2S_MCLK_MULTIPLE_256;

channel: c.i2s_chan_handle_t,
/// The rate the I2S clock dividers produce, which can differ from `CONFIG_NESTALGIE_AUDIO_SAMPLE_RATE`.
sample_rate: u32,
/// The buffer the core fills. `play` copies it into the DMA buffers, so the core refills the same one.
buffer: Buffer = undefined,
underruns_reported: u32 = 0,

/// DMA buffers the driver sent again because none was queued. Only `onSendQueueOverflow` writes it, from the I2S interrupt.
var underruns: std.atomic.Value(u32) = .init(0);

pub fn init() idf.Error!Audio {
    const channel_config: c.i2s_chan_config_t = .{
        .id = c.I2S_NUM_AUTO,
        .role = c.I2S_ROLE_MASTER,
        .dma_desc_num = c.CONFIG_NESTALGIE_AUDIO_BUFFER_COUNT,
        .dma_frame_num = c.CONFIG_NESTALGIE_AUDIO_BUFFER_SAMPLES,
        .unnamed_0 = .{ .auto_clear_after_cb = true },
    };
    var channel: c.i2s_chan_handle_t = null;
    try idf.check(c.i2s_new_channel(&channel_config, &channel, null));

    const std_config: idf.I2sStdConfig = .{
        .clk_cfg = .{
            .sample_rate_hz = c.CONFIG_NESTALGIE_AUDIO_SAMPLE_RATE,
            .clk_src = c.I2S_CLK_SRC_DEFAULT,
            .mclk_multiple = mclk_multiple,
        },
        .slot_cfg = .{
            .data_bit_width = c.I2S_DATA_BIT_WIDTH_16BIT,
            .slot_bit_width = c.I2S_SLOT_BIT_WIDTH_AUTO,
            .slot_mode = c.I2S_SLOT_MODE_MONO,
            .slot_mask = c.I2S_STD_SLOT_BOTH,
            .ws_width = 16,
            .bit_shift = true,
            .left_align = true,
        },
        .gpio_cfg = .{
            .bclk = c.CONFIG_NESTALGIE_AUDIO_PIN_BCLK,
            .ws = c.CONFIG_NESTALGIE_AUDIO_PIN_LRCLK,
            .dout = c.CONFIG_NESTALGIE_AUDIO_PIN_DIN,
        },
    };
    try idf.check(c.i2s_channel_init_std_mode(channel, @ptrCast(&std_config)));

    const callbacks: c.i2s_event_callbacks_t = .{ .on_send_q_ovf = onSendQueueOverflow };
    try idf.check(c.i2s_channel_register_event_callback(channel, &callbacks, null));

    var info: c.i2s_chan_info_t = .{};
    try idf.check(c.i2s_channel_get_info(channel, &info));
    // `i2s_chan_info_t.bclk_hz` is the requested rate times the frame bits. `mclk_hz` is the divided clock
    // and BCLK divides it by an integer, so the sample rate follows from `mclk_hz` alone.
    const sample_rate: u32 = (info.mclk_hz + mclk_multiple / 2) / mclk_multiple;

    try idf.check(c.i2s_channel_enable(channel));
    std.log.info("I2S plays at {d} Hz", .{sample_rate});
    return .{ .channel = channel, .sample_rate = sample_rate };
}

/// Copies `samples` into the DMA buffers. Blocks while all but one DMA buffer are queued, which paces the emulator.
pub fn play(self: Audio, samples: []const i16) void {
    var bytes_written: usize = 0;
    idf.check(c.i2s_channel_write(self.channel, samples.ptr, samples.len * @sizeOf(i16), &bytes_written, c.portMAX_DELAY)) catch |err|
        std.debug.panic("cannot queue audio: {t}", .{err});
}

/// Returns the underruns since the previous call.
pub fn takeUnderruns(self: *Audio) u32 {
    const total = underruns.load(.monotonic);
    defer self.underruns_reported = total;
    return total -% self.underruns_reported;
}

fn onSendQueueOverflow(_: c.i2s_chan_handle_t, _: [*c]c.i2s_event_data_t, _: ?*anyopaque) callconv(.c) bool {
    // A load and a store instead of `fetchAdd`, because this interrupt is the only writer.
    underruns.store(underruns.load(.monotonic) +% 1, .monotonic);
    return false;
}
