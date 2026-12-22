//! Glue between Zig and ESP-IDF.
const std = @import("std");

/// Every IDF declaration comes from the bundle that `main/CMakeLists.txt` preprocesses from `main/zig_cimport.c`.
pub const c = @cImport(@cInclude("zig_cimport_bundle.h"));

pub const Error = error{
    Fail,
    NoMem,
    InvalidArg,
    InvalidState,
    InvalidSize,
    NotFound,
    NotSupported,
    Timeout,
    InvalidResponse,
    InvalidCrc,
    InvalidVersion,
    InvalidMac,
    NotFinished,
    NotAllowed,
    Unmapped,
};

pub fn check(code: c.esp_err_t) Error!void {
    return switch (code) {
        c.ESP_OK => {},
        c.ESP_FAIL => error.Fail,
        c.ESP_ERR_NO_MEM => error.NoMem,
        c.ESP_ERR_INVALID_ARG => error.InvalidArg,
        c.ESP_ERR_INVALID_STATE => error.InvalidState,
        c.ESP_ERR_INVALID_SIZE => error.InvalidSize,
        c.ESP_ERR_NOT_FOUND => error.NotFound,
        c.ESP_ERR_NOT_SUPPORTED => error.NotSupported,
        c.ESP_ERR_TIMEOUT => error.Timeout,
        c.ESP_ERR_INVALID_RESPONSE => error.InvalidResponse,
        c.ESP_ERR_INVALID_CRC => error.InvalidCrc,
        c.ESP_ERR_INVALID_VERSION => error.InvalidVersion,
        c.ESP_ERR_INVALID_MAC => error.InvalidMac,
        c.ESP_ERR_NOT_FINISHED => error.NotFinished,
        c.ESP_ERR_NOT_ALLOWED => error.NotAllowed,
        else => {
            std.log.err("{s} (0x{x})", .{ std.mem.span(c.esp_err_to_name(code)), code });
            return error.Unmapped;
        },
    };
}

/// `CONFIG_LOG_MAXIMUM_LEVEL` filters at compile time. `esp_log_write` applies the runtime tag levels.
pub const log_level: std.log.Level = switch (c.CONFIG_LOG_MAXIMUM_LEVEL) {
    0, 1 => .err,
    2 => .warn,
    3 => .info,
    else => .debug,
};

/// Writes `std.log` messages in the same format as the `ESP_LOGx` macros.
pub fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const tag = if (scope == .default) "nestalgie" else @tagName(scope);
    const esp_level, const prefix = switch (level) {
        .err => .{ c.ESP_LOG_ERROR, c.LOG_COLOR_E ++ "E" },
        .warn => .{ c.ESP_LOG_WARN, c.LOG_COLOR_W ++ "W" },
        .info => .{ c.ESP_LOG_INFO, c.LOG_COLOR_I ++ "I" },
        .debug => .{ c.ESP_LOG_DEBUG, c.LOG_COLOR_D ++ "D" },
    };

    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(buffer[0 .. buffer.len - 1]);
    // A message longer than the buffer is truncated.
    writer.print(format, args) catch {};
    buffer[writer.end] = 0;

    c.esp_log_write(
        esp_level,
        tag,
        prefix ++ " (%lu) %s: %s" ++ c.LOG_RESET_COLOR ++ "\n",
        @as(c_ulong, c.esp_log_timestamp()),
        tag,
        &buffer,
    );
}

/// Ends a Zig panic through the IDF panic handler, which prints the backtrace and resets the chip.
pub fn abort(message: []const u8, _: ?usize) noreturn {
    var details: [128:0]u8 = undefined;
    const len = @min(message.len, details.len);
    @memcpy(details[0..len], message[0..len]);
    details[len] = 0;
    c.esp_system_abort(&details);
}
