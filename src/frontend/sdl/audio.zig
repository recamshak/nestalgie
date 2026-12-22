const std = @import("std");
const c = @cImport({
    @cInclude("SDL3/SDL.h");
});

pub const AudioError = error{
    InitError,
};

const Self = @This();

pub const sample_rate = 44_100;
const samples_per_frame = sample_rate / 60;
/// About 2.5 frames. Lower targets crackle when the device pulls in large chunks. Higher ones add latency.
const target_queued_bytes = (samples_per_frame * 5 / 2) * @sizeOf(i16);

stream: *c.SDL_AudioStream = undefined,
/// `SDL_PutAudioStreamData` copies the samples, so the core refills the same buffer.
buffer: [256]i16 = undefined,

pub fn init(self: *Self) !void {
    const audio_specs = c.SDL_AudioSpec{
        .channels = 1,
        .freq = sample_rate,
        .format = c.SDL_AUDIO_S16,
    };

    if (!c.SDL_Init(c.SDL_INIT_AUDIO)) {
        std.log.err("Couldn't initialize SDL: {s}", .{c.SDL_GetError()});
        return AudioError.InitError;
    }
    if (c.SDL_OpenAudioDeviceStream(c.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &audio_specs, null, null)) |stream| {
        self.stream = stream;
    } else {
        std.log.err("Could not create SDL Audio device: {s}", .{c.SDL_GetError()});
        return AudioError.InitError;
    }

    if (!c.SDL_ResumeAudioStreamDevice(self.stream)) {
        std.log.err("Could not start audio playback: {s}", .{c.SDL_GetError()});
        return AudioError.InitError;
    }
}

pub fn swapBuffer(self: *Self, filled: []i16) []i16 {
    while (c.SDL_GetAudioStreamQueued(self.stream) > target_queued_bytes) c.SDL_Delay(1);
    if (!c.SDL_PutAudioStreamData(self.stream, filled.ptr, @intCast(filled.len * @sizeOf(i16)))) {
        std.log.err("Could not queue audio data: {s}", .{c.SDL_GetError()});
    }
    return &self.buffer;
}
