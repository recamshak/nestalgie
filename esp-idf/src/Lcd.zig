//! ST7789 SPI panel in landscape, 320×240, with the 256-pixel picture centered horizontally.
//! The PPU writes scanlines straight into the DMA band buffers that the panel is fed from.
const std = @import("std");
const nestalgie = @import("nestalgie");
const idf = @import("idf.zig");
const c = idf.c;
const band_buffers = @import("band_buffers.zig");
const spi_bus = @import("spi_bus.zig");

const Lcd = @This();

/// The rows of the panel outside this range stay black.
pub const visible_scanline_range: nestalgie.ScanlineRange = .{
    .first = c.CONFIG_NESTALGIE_LCD_FIRST_LINE,
    .last = c.CONFIG_NESTALGIE_LCD_LAST_LINE,
};

const Bands = band_buffers.BandBuffers(c.CONFIG_NESTALGIE_LCD_BAND_HEIGHT, visible_scanline_range);

const panel_width = 320;
const picture_x = (panel_width - band_buffers.width) / 2;

/// Narrower than one scanline, so that a band buffer of any height holds at least one row of a strip.
const clear_strip_width = 32;

/// The ST7789 datasheet requires 120 ms between a reset in sleep mode, its state after power-on, and the Sleep Out
/// command that starts `esp_lcd_panel_init`. `esp_lcd_panel_reset` waits 20 ms at most.
const sleep_out_delay_ticks = c.CONFIG_FREERTOS_HZ * 120 / 1000;

/// The largest transfer the SPI bus must accept.
pub const max_transfer_bytes = @sizeOf(Bands.Buffer);

panel: c.esp_lcd_panel_handle_t,
bands: Bands,

/// Color transfers handed to the SPI driver. Only the emulator task writes it.
var transfers_queued: u32 = 0;
/// Color transfers the SPI driver finished. Only `onColorTransferDone` writes it, from the SPI interrupt.
var transfers_completed: std.atomic.Value(u32) = .init(0);

/// Sets up the panel, clears it and allocates the band buffers.
/// `spi_bus.init` must run first.
pub fn init() idf.Error!Lcd {
    const io_config: idf.LcdPanelIoSpiConfig = .{
        .cs_gpio_num = c.CONFIG_NESTALGIE_LCD_PIN_CS,
        .dc_gpio_num = c.CONFIG_NESTALGIE_LCD_PIN_DC,
        .spi_mode = 0,
        .pclk_hz = c.CONFIG_NESTALGIE_LCD_PIXEL_CLOCK_HZ,
        .trans_queue_depth = 10,
        .on_color_trans_done = onColorTransferDone,
        .lcd_cmd_bits = 8,
        .lcd_param_bits = 8,
    };
    var io: c.esp_lcd_panel_io_handle_t = null;
    try idf.check(c.esp_lcd_new_panel_io_spi(spi_bus.host, @ptrCast(&io_config), &io));

    const panel_config: idf.LcdPanelDevConfig = .{
        .reset_gpio_num = c.CONFIG_NESTALGIE_LCD_PIN_RST,
        .rgb_ele_order = c.LCD_RGB_ELEMENT_ORDER_RGB,
        .data_endian = c.LCD_RGB_DATA_ENDIAN_LITTLE,
        .bits_per_pixel = 16,
    };
    var panel: c.esp_lcd_panel_handle_t = null;
    try idf.check(c.esp_lcd_new_panel_st7789(io, @ptrCast(&panel_config), &panel));
    try idf.check(c.esp_lcd_panel_reset(panel));
    c.vTaskDelay(sleep_out_delay_ticks);
    try idf.check(c.esp_lcd_panel_init(panel));
    try idf.check(c.esp_lcd_panel_swap_xy(panel, true));
    try idf.check(c.esp_lcd_panel_mirror(panel, false, true));

    const lcd: Lcd = .{ .panel = panel, .bands = .init(.{ try allocateBandBuffer(), try allocateBandBuffer() }) };
    try lcd.clear(lcd.bands.buffers[0]);
    try idf.check(c.esp_lcd_panel_disp_on_off(panel, true));
    return lcd;
}

fn allocateBandBuffer() idf.Error!*Bands.Buffer {
    const memory = c.spi_bus_dma_memory_alloc(spi_bus.host, @sizeOf(Bands.Buffer), 0) orelse return error.NoMem;
    return @ptrCast(@alignCast(memory));
}

/// Sends black from `scratch` to the whole panel. The picture never covers the columns beside it or the hidden rows, and the rest
/// would show noise until the first frame, which can take long without an SD card.
fn clear(self: Lcd, scratch: *Bands.Buffer) idf.Error!void {
    const black: []u16 = std.mem.bytesAsSlice(u16, std.mem.asBytes(scratch));
    @memset(black, 0);
    const rows_per_transfer = black.len / clear_strip_width;
    for (0..panel_width / clear_strip_width) |strip| {
        const x_start: c_int = @intCast(strip * clear_strip_width);
        var y_start: usize = 0;
        while (y_start < band_buffers.height) : (y_start += rows_per_transfer) {
            const y_end = @min(y_start + rows_per_transfer, band_buffers.height);
            try self.draw(x_start, y_start, x_start + clear_strip_width, y_end, black.ptr);
        }
    }
    while (transfersInFlight() != 0) std.atomic.spinLoopHint();
}

pub fn beginScanline(self: *Lcd, y: u8) *band_buffers.Scanline {
    // `esp_lcd_panel_draw_bitmap` drains the previous transfer before it queues a band, so with the
    // current IDF SPI driver this never waits. It keeps the buffer reuse independent of that driver detail.
    if (Bands.startsBand(y)) {
        while (transfersInFlight() >= Bands.buffer_count) std.atomic.spinLoopHint();
    }
    return self.bands.scanline(y);
}

/// Sends the band that scanline `y` completes.
pub fn endScanline(self: *Lcd, y: u8) void {
    const band = self.bands.endScanline(y) orelse return;
    self.draw(picture_x, band.y_start, picture_x + band_buffers.width, band.y_end, band.rows.ptr) catch |err|
        std.debug.panic("cannot send band {d}..{d} to the LCD: {t}", .{ band.y_start, band.y_end, err });
}

fn draw(self: Lcd, x_start: c_int, y_start: usize, x_end: c_int, y_end: usize, pixels: *const anyopaque) idf.Error!void {
    try idf.check(c.esp_lcd_panel_draw_bitmap(self.panel, x_start, @intCast(y_start), x_end, @intCast(y_end), pixels));
    // Only this task reads the counters, so a transfer that completes before this increment is never seen as negative.
    transfers_queued +%= 1;
}

fn transfersInFlight() u32 {
    return transfers_queued -% transfers_completed.load(.acquire);
}

/// The SPI interrupt is IRAM-safe (`CONFIG_SPI_MASTER_ISR_IN_IRAM`), so its callback lives in IRAM too.
fn onColorTransferDone(_: c.esp_lcd_panel_io_handle_t, _: [*c]c.esp_lcd_panel_io_event_data_t, _: ?*anyopaque) linksection(".iram1.nestalgie_lcd") callconv(.c) bool {
    // A load and a store instead of `fetchAdd`, because this interrupt is the only writer.
    transfers_completed.store(transfers_completed.load(.monotonic) +% 1, .release);
    return false;
}
