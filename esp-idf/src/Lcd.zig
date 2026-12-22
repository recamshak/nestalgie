//! ST7789 SPI panel in landscape, 320×240, with the 256-pixel picture centered horizontally.
const std = @import("std");
const idf = @import("idf.zig");
const c = idf.c;
const band_buffers = @import("band_buffers.zig");

const Lcd = @This();

pub const Bands = band_buffers.BandBuffers(c.CONFIG_NESTALGIE_LCD_BAND_HEIGHT);

const panel_width = 320;
const picture_x = (panel_width - band_buffers.width) / 2;
const spi_host = c.SPI2_HOST;

panel: c.esp_lcd_panel_handle_t,

/// Color transfers handed to the SPI driver. Only the emulator task writes it.
var transfers_queued: u32 = 0;
/// Color transfers the SPI driver finished. Only `onColorTransferDone` writes it, from the SPI interrupt.
var transfers_completed: std.atomic.Value(u32) = .init(0);

/// Sets up the panel, clears the columns beside the picture and allocates the band buffers.
pub fn init() idf.Error!struct { Lcd, Bands } {
    const bus_config: c.spi_bus_config_t = .{
        .unnamed_0 = .{ .mosi_io_num = c.CONFIG_NESTALGIE_LCD_PIN_MOSI },
        .unnamed_1 = .{ .miso_io_num = -1 },
        .sclk_io_num = c.CONFIG_NESTALGIE_LCD_PIN_SCLK,
        .unnamed_2 = .{ .quadwp_io_num = -1 },
        .unnamed_3 = .{ .quadhd_io_num = -1 },
        .max_transfer_sz = @sizeOf(Bands.Buffer),
    };
    try idf.check(c.spi_bus_initialize(spi_host, &bus_config, c.SPI_DMA_CH_AUTO));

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
    try idf.check(c.esp_lcd_new_panel_io_spi(spi_host, @ptrCast(&io_config), &io));

    const panel_config: idf.LcdPanelDevConfig = .{
        .reset_gpio_num = c.CONFIG_NESTALGIE_LCD_PIN_RST,
        .rgb_ele_order = c.LCD_RGB_ELEMENT_ORDER_RGB,
        .data_endian = c.LCD_RGB_DATA_ENDIAN_LITTLE,
        .bits_per_pixel = 16,
    };
    var lcd: Lcd = .{ .panel = null };
    try idf.check(c.esp_lcd_new_panel_st7789(io, @ptrCast(&panel_config), &lcd.panel));
    try idf.check(c.esp_lcd_panel_reset(lcd.panel));
    try idf.check(c.esp_lcd_panel_init(lcd.panel));
    try idf.check(c.esp_lcd_panel_swap_xy(lcd.panel, true));
    try idf.check(c.esp_lcd_panel_mirror(lcd.panel, false, true));

    const bands: Bands = .init(.{ try allocateBandBuffer(), try allocateBandBuffer() });
    try lcd.clearSideColumns(bands.buffers[0]);
    try idf.check(c.esp_lcd_panel_disp_on_off(lcd.panel, true));
    return .{ lcd, bands };
}

fn allocateBandBuffer() idf.Error!*Bands.Buffer {
    const memory = c.spi_bus_dma_memory_alloc(spi_host, @sizeOf(Bands.Buffer), 0) orelse return error.NoMem;
    return @ptrCast(@alignCast(memory));
}

/// Sends black from `scratch` to both columns beside the picture.
fn clearSideColumns(self: Lcd, scratch: *Bands.Buffer) idf.Error!void {
    const black: []u16 = std.mem.bytesAsSlice(u16, std.mem.asBytes(scratch));
    @memset(black, 0);
    const rows_per_transfer = black.len / picture_x;
    for ([_]c_int{ 0, picture_x + band_buffers.width }) |x_start| {
        var y_start: usize = 0;
        while (y_start < band_buffers.height) : (y_start += rows_per_transfer) {
            const y_end = @min(y_start + rows_per_transfer, band_buffers.height);
            try self.draw(x_start, y_start, x_start + picture_x, y_end, black.ptr);
        }
    }
    while (isBusy()) std.atomic.spinLoopHint();
}

pub fn isBusy() bool {
    return transfersInFlight() != 0;
}

/// Blocks until the band buffer about to be written is no longer read by a transfer.
/// `esp_lcd_panel_draw_bitmap` already drains the previous transfer before it queues a band, so this
/// returns immediately with the current IDF SPI driver. It keeps the buffer reuse independent of that detail.
pub fn waitForFreeBandBuffer() void {
    while (transfersInFlight() >= Bands.buffer_count) std.atomic.spinLoopHint();
}

pub fn drawBand(self: Lcd, band: band_buffers.Band) void {
    self.draw(picture_x, band.y_start, picture_x + band_buffers.width, band.y_end, band.rows.ptr) catch |err|
        std.debug.panic("cannot send band {d}..{d} to the LCD: {t}", .{ band.y_start, band.y_end, err });
}

fn draw(self: Lcd, x_start: c_int, y_start: usize, x_end: c_int, y_end: usize, pixels: *const anyopaque) idf.Error!void {
    transfers_queued +%= 1;
    try idf.check(c.esp_lcd_panel_draw_bitmap(self.panel, x_start, @intCast(y_start), x_end, @intCast(y_end), pixels));
}

fn transfersInFlight() u32 {
    return transfers_queued -% transfers_completed.load(.acquire);
}

fn onColorTransferDone(_: c.esp_lcd_panel_io_handle_t, _: [*c]c.esp_lcd_panel_io_event_data_t, _: ?*anyopaque) callconv(.c) bool {
    transfers_completed.store(transfers_completed.raw +% 1, .release);
    return false;
}
