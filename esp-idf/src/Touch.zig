//! XPT2046 resistive touch controller on the shared SPI bus.
const std = @import("std");
const idf = @import("idf.zig");
const Settings = @import("Settings.zig");
const spi_bus = @import("spi_bus.zig");
const c = idf.c;

const Touch = @This();

const log_scope = .touch;
const log = std.log.scoped(log_scope);

const clock_hz = 2_000_000;

/// Separates a finger from the noise of an untouched screen, in the unit of `Sample.pressure`.
const pressure_threshold = 400;

/// Raw distance between two opposite edges of a typical module. The electrodes do not cover the full 12-bit range.
const raw_screen_span = 3500;

/// Control bytes of 12-bit differential conversions. The controller stays powered after each one except `z2_power_down`.
const Command = enum(u8) {
    z1 = 0xB1,
    z2 = 0xC1,
    x = 0xD1,
    y = 0x91,
    z2_power_down = 0xC0,
};

/// Single conversions of a resting finger scatter over about 5% of the screen, which is enough to lock the axis of a swipe.
const conversions_per_axis = 7;

/// The first conversion after switching the electrodes may not have settled, so its result is unused.
/// The pressure is measured before and after the position, because a finger that lifts in between leaves a wrong position.
const commands = [_]Command{ .z1, .z1, .z2 } ++
    [_]Command{.x} ++ @as([conversions_per_axis]Command, @splat(.x)) ++
    [_]Command{.y} ++ @as([conversions_per_axis]Command, @splat(.y)) ++
    [_]Command{ .z1, .z1, .z2_power_down };
const first_pressure_index = 1;
const x_index = 4;
const y_index = x_index + conversions_per_axis + 1;
const last_pressure_index = commands.len - 2;

comptime {
    std.debug.assert(commands[first_pressure_index] == .z1 and commands[first_pressure_index + 1] == .z2);
    std.debug.assert(commands[x_index] == .x and commands[x_index + conversions_per_axis - 1] == .x);
    std.debug.assert(commands[y_index] == .y and commands[y_index + conversions_per_axis - 1] == .y);
    std.debug.assert(commands[last_pressure_index] == .z1 and commands[last_pressure_index + 1] == .z2_power_down);
}

/// Each result arrives in the two bytes after its command, the second of which overlaps the next command.
/// The DMA needs a length divisible by 4.
const transfer_bytes = std.mem.alignForward(usize, commands.len * 2 + 1, 4);

/// Variable, because the DMA cannot read constants from flash.
var tx_buffer: [transfer_bytes]u8 align(4) = encodeCommands();
var rx_buffer: [transfer_bytes]u8 align(4) = undefined;
var transaction: c.spi_transaction_t = undefined;

const Sample = struct { pressure: i32, x: u16, y: u16 };

device: c.spi_device_handle_t,
/// Null while the screen is not touched.
position: ?Settings.Position = null,

/// Queues the first transfer. `spi_bus.init` must run first.
pub fn init() idf.Error!Touch {
    // Debug messages of every component would slow the emulator down, because the SPI driver logs each use of the bus.
    c.esp_log_level_set(@tagName(log_scope), c.ESP_LOG_DEBUG);
    const config: c.spi_device_interface_config_t = .{
        .mode = 0,
        .clock_speed_hz = clock_hz,
        .spics_io_num = c.CONFIG_NESTALGIE_TOUCH_PIN_CS,
        .queue_size = 1,
    };
    var device: c.spi_device_handle_t = null;
    try idf.check(c.spi_bus_add_device(spi_bus.host, &config, &device));
    const touch: Touch = .{ .device = device };
    try touch.queueTransfer();
    return touch;
}

/// Returns the position measured by the transfer that the previous call queued, and queues the next transfer.
/// Never waits for the bus. The position stays the same while the transfer is unfinished.
pub fn poll(self: *Touch) idf.Error!?Settings.Position {
    const no_wait = 0;
    var finished: [*c]c.spi_transaction_t = null;
    idf.check(c.spi_device_get_trans_result(self.device, &finished, no_wait)) catch |err| switch (err) {
        error.Timeout => return self.position,
        else => return err,
    };
    self.position = touchedPosition(decodeSample());
    try self.queueTransfer();
    return self.position;
}

fn queueTransfer(self: Touch) idf.Error!void {
    transaction = .{
        .length = transfer_bytes * 8,
        .unnamed_0 = .{ .tx_buffer = &tx_buffer },
        .unnamed_1 = .{ .rx_buffer = &rx_buffer },
    };
    try idf.check(c.spi_device_queue_trans(self.device, &transaction, 0));
}

fn encodeCommands() [transfer_bytes]u8 {
    var bytes: [transfer_bytes]u8 = @splat(0);
    for (commands, 0..) |command, index| bytes[index * 2] = @intFromEnum(command);
    return bytes;
}

fn decodeSample() Sample {
    return .{
        .pressure = @min(pressureAt(first_pressure_index), pressureAt(last_pressure_index)),
        .x = medianAt(x_index),
        .y = medianAt(y_index),
    };
}

/// `z1_index` is the index of a Z1 command that a Z2 command follows.
fn pressureAt(z1_index: usize) i32 {
    return @as(i32, conversionResult(z1_index)) + std.math.maxInt(u12) - conversionResult(z1_index + 1);
}

fn medianAt(first_index: usize) u16 {
    var results: [conversions_per_axis]u16 = undefined;
    for (&results, first_index..) |*result, index| result.* = conversionResult(index);
    std.mem.sort(u16, &results, {}, std.sort.asc(u16));
    return results[conversions_per_axis / 2];
}

fn conversionResult(command_index: usize) u16 {
    // One busy bit precedes the 12 result bits and three padding bits follow them.
    return std.mem.readInt(u16, rx_buffer[command_index * 2 + 1 ..][0..2], .big) >> 3 & std.math.maxInt(u12);
}

fn touchedPosition(sample: Sample) ?Settings.Position {
    if (sample.pressure <= pressure_threshold) return null;
    log.debug("pressure {d}, x {d}, y {d}", .{ sample.pressure, sample.x, sample.y });
    const swap_xy = @hasDecl(c, "CONFIG_NESTALGIE_TOUCH_SWAP_XY");
    const raw_x, const raw_y = if (swap_xy) .{ sample.y, sample.x } else .{ sample.x, sample.y };
    return .{
        .x = screenCoordinate(raw_x, @hasDecl(c, "CONFIG_NESTALGIE_TOUCH_MIRROR_X")),
        .y = screenCoordinate(raw_y, @hasDecl(c, "CONFIG_NESTALGIE_TOUCH_MIRROR_Y")),
    };
}

/// Mirroring negates the coordinate, because the origin of a `Settings.Position` is arbitrary.
fn screenCoordinate(raw: u16, mirror: bool) f32 {
    const coordinate = @as(f32, @floatFromInt(raw)) / raw_screen_span;
    return if (mirror) -coordinate else coordinate;
}
