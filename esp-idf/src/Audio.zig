//! MAX98357A on an I2S channel in standard Philips mode, 16-bit mono.
//! The DMA buffers are cleared once sent, so an underrun plays silence.
const std = @import("std");
const idf = @import("idf.zig");
const SkipPolicy = @import("SkipPolicy.zig");
const Volume = @import("Volume.zig");
const c = idf.c;

const Audio = @This();

const dma_buffer_count: u32 = c.CONFIG_NESTALGIE_AUDIO_BUFFER_COUNT;

pub const buffer_samples = c.CONFIG_NESTALGIE_AUDIO_BUFFER_SAMPLES;
pub const Buffer = [buffer_samples]i16;

const mclk_multiple: u32 = c.I2S_MCLK_MULTIPLE_256;

channel: c.i2s_chan_handle_t,
/// The rate the I2S clock dividers produce, which can differ from `CONFIG_NESTALGIE_AUDIO_SAMPLE_RATE`.
sample_rate: u32,
/// The buffer the core fills.
buffer: Buffer = undefined,
volume: Volume,
underruns_reported: u32 = 0,
buffers_played: u32 = 0,

/// Silent DMA buffers sent because the emulator queued none in time. Only `onSendQueueOverflow` writes it, from the I2S interrupt.
var underruns: std.atomic.Value(u32) = .init(0);
/// DMA buffers sent, including silent ones. Only `onSent` writes it, from the I2S interrupt.
var buffers_sent: std.atomic.Value(u32) = .init(0);

/// Sets up the channel, which stays silent until `start`.
pub fn init(volume: Volume) idf.Error!Audio {
    const channel_config: c.i2s_chan_config_t = .{
        .id = c.I2S_NUM_AUTO,
        .role = c.I2S_ROLE_MASTER,
        .dma_desc_num = dma_buffer_count,
        .dma_frame_num = buffer_samples,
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

    const callbacks: c.i2s_event_callbacks_t = .{ .on_sent = onSent, .on_send_q_ovf = onSendQueueOverflow };
    try idf.check(c.i2s_channel_register_event_callback(channel, &callbacks, null));

    var info: c.i2s_chan_info_t = .{};
    try idf.check(c.i2s_channel_get_info(channel, &info));
    // `i2s_chan_info_t.bclk_hz` is the requested rate times the frame bits. `mclk_hz` is the divided clock
    // and BCLK divides it by an integer, so the sample rate follows from `mclk_hz` alone.
    const sample_rate: u32 = (info.mclk_hz + mclk_multiple / 2) / mclk_multiple;

    std.log.info("I2S plays at {d} Hz", .{sample_rate});
    return .{ .channel = channel, .sample_rate = sample_rate, .volume = volume };
}

/// Must run right before the first `play`, because the DMA queue drains from here on.
pub fn start(self: *const Audio) idf.Error!void {
    try idf.check(c.i2s_channel_enable(self.channel));
}

/// Scales `samples` in place and copies them into a DMA buffer. Blocks while all DMA buffers are queued, which paces
/// the emulator.
pub fn play(self: *Audio, samples: *Buffer) void {
    self.volume.apply(samples);
    var bytes_written: usize = 0;
    idf.check(c.i2s_channel_write(self.channel, samples, @sizeOf(Buffer), &bytes_written, c.portMAX_DELAY)) catch |err|
        std.debug.panic("cannot queue audio: {t}", .{err});
    self.buffers_played +%= 1;
}

pub fn queue(self: *const Audio) SkipPolicy.AudioQueue {
    // An underrun sends a buffer that was already free, so it frees none.
    const buffers_freed = buffers_sent.load(.monotonic) -% underruns.load(.monotonic);
    const free_buffers = buffers_freed -% self.buffers_played;
    return .{ .queued_buffers = dma_buffer_count - free_buffers, .capacity = dma_buffer_count };
}

/// Returns the underruns since the previous call.
pub fn takeUnderruns(self: *Audio) u32 {
    const total = underruns.load(.monotonic);
    defer self.underruns_reported = total;
    return total -% self.underruns_reported;
}

fn onSent(_: c.i2s_chan_handle_t, _: [*c]c.i2s_event_data_t, _: ?*anyopaque) callconv(.c) bool {
    incrementFromOnlyWriter(&buffers_sent);
    return false;
}

fn onSendQueueOverflow(_: c.i2s_chan_handle_t, _: [*c]c.i2s_event_data_t, _: ?*anyopaque) callconv(.c) bool {
    incrementFromOnlyWriter(&underruns);
    return false;
}

/// A load and a store suffice instead of `fetchAdd`, because the I2S interrupt is the only writer.
fn incrementFromOnlyWriter(counter: *std.atomic.Value(u32)) void {
    counter.store(counter.load(.monotonic) +% 1, .monotonic);
}
