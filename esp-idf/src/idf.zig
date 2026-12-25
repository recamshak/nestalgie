//! Glue between Zig and ESP-IDF.
const std = @import("std");

/// Every IDF declaration comes from the bundle that `main/CMakeLists.txt` preprocesses from `main/zig_cimport.c`.
pub const c = @import("idf_c");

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
    NvsNotFound,
    NvsNoFreePages,
    NvsNewVersionFound,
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
        c.ESP_ERR_NVS_NOT_FOUND => error.NvsNotFound,
        c.ESP_ERR_NVS_NO_FREE_PAGES => error.NvsNoFreePages,
        c.ESP_ERR_NVS_NEW_VERSION_FOUND => error.NvsNewVersionFound,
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

/// Mirrors `esp_lcd_panel_io_spi_config_t` from `esp_lcd_io_spi.h`. translate-c demotes the C struct to an
/// opaque type because of its `flags` bitfield.
pub const LcdPanelIoSpiConfig = extern struct {
    cs_gpio_num: c.gpio_num_t,
    dc_gpio_num: c.gpio_num_t,
    spi_mode: c_int,
    pclk_hz: c_uint,
    trans_queue_depth: usize,
    on_color_trans_done: c.esp_lcd_panel_io_color_trans_done_cb_t = null,
    user_ctx: ?*anyopaque = null,
    lcd_cmd_bits: c_int,
    lcd_param_bits: c_int,
    cs_ena_pretrans: u8 = 0,
    cs_ena_posttrans: u8 = 0,
    flags: packed struct(c_uint) {
        dc_high_on_cmd: bool = false,
        dc_low_on_data: bool = false,
        dc_low_on_param: bool = false,
        octal_mode: bool = false,
        quad_mode: bool = false,
        sio_mode: bool = false,
        psram_dma_direct: bool = false,
        lsb_first: bool = false,
        cs_high_active: bool = false,
        _: u23 = 0,
    } = .{},

    comptime {
        // `main/zig_cimport.c` asserts the same layout of the C struct.
        std.debug.assert(@sizeOf(LcdPanelIoSpiConfig) == 44);
        std.debug.assert(@offsetOf(LcdPanelIoSpiConfig, "flags") == 40);
    }
};

/// Mirrors `esp_lcd_panel_dev_config_t` from `esp_lcd_panel_dev.h`. translate-c demotes the C struct to an
/// opaque type because of its `flags` bitfield.
pub const LcdPanelDevConfig = extern struct {
    rgb_ele_order: c.lcd_rgb_element_order_t,
    data_endian: c.lcd_rgb_data_endian_t,
    bits_per_pixel: u32,
    reset_gpio_num: c.gpio_num_t,
    vendor_config: ?*anyopaque = null,
    flags: packed struct(u32) {
        reset_active_high: bool = false,
        _: u31 = 0,
    } = .{},

    comptime {
        // `main/zig_cimport.c` asserts the same layout of the C struct.
        std.debug.assert(@sizeOf(LcdPanelDevConfig) == 24);
        std.debug.assert(@offsetOf(LcdPanelDevConfig, "reset_gpio_num") == 12);
        std.debug.assert(@offsetOf(LcdPanelDevConfig, "flags") == 20);
    }
};

/// Mirrors `i2s_std_config_t` from `driver/i2s_std.h`. translate-c demotes the C struct to an opaque type
/// because of the `invert_flags` bitfield in `gpio_cfg`.
pub const I2sStdConfig = extern struct {
    clk_cfg: c.i2s_std_clk_config_t,
    slot_cfg: c.i2s_std_slot_config_t,
    gpio_cfg: extern struct {
        mclk: c.gpio_num_t = c.I2S_GPIO_UNUSED,
        bclk: c.gpio_num_t,
        ws: c.gpio_num_t,
        dout: c.gpio_num_t,
        din: c.gpio_num_t = c.I2S_GPIO_UNUSED,
        invert_flags: packed struct(u32) {
            mclk_inv: bool = false,
            bclk_inv: bool = false,
            ws_inv: bool = false,
            _: u29 = 0,
        } = .{},
    },

    comptime {
        // `main/zig_cimport.c` asserts the same layout of the C struct.
        std.debug.assert(@sizeOf(I2sStdConfig) == 72);
        std.debug.assert(@offsetOf(I2sStdConfig, "gpio_cfg") == 48);
    }
};

/// Mirrors `ledc_channel_config_t` from `driver/ledc.h`. translate-c demotes the C struct to an opaque type
/// because of its `flags` bitfield.
pub const LedcChannelConfig = extern struct {
    gpio_num: c_int,
    speed_mode: c.ledc_mode_t,
    channel: c.ledc_channel_t,
    intr_type: c.ledc_intr_type_t = c.LEDC_INTR_DISABLE,
    timer_sel: c.ledc_timer_t,
    duty: u32,
    hpoint: c_int = 0,
    sleep_mode: c.ledc_sleep_mode_t = c.LEDC_SLEEP_MODE_NO_ALIVE_NO_PD,
    flags: packed struct(c_uint) {
        output_invert: bool = false,
        _: u31 = 0,
    } = .{},
    deconfigure: bool = false,

    comptime {
        // `main/zig_cimport.c` asserts the same layout of the C struct.
        std.debug.assert(@sizeOf(LedcChannelConfig) == 40);
        std.debug.assert(@offsetOf(LedcChannelConfig, "flags") == 32);
    }
};

/// Storage for an `sdmmc_card_t` from `sd_protocol_types.h`, which only IDF functions access. translate-c demotes
/// the C struct to an opaque type because of its bitfields. `main/zig_cimport.c` asserts its size.
pub const SdmmcCard = extern struct {
    storage: [204]u8 align(@alignOf(u32)),
};
