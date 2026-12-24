//! The SPI bus shared by the LCD and the SD card.
const idf = @import("idf.zig");
const c = idf.c;

pub const host = c.SPI2_HOST;

pub fn init(max_transfer_bytes: c_int) idf.Error!void {
    // A device whose driver has not started yet must not react to the traffic of the other one.
    try deselect(c.CONFIG_NESTALGIE_LCD_PIN_CS);
    try deselect(c.CONFIG_NESTALGIE_SD_PIN_CS);

    const config: c.spi_bus_config_t = .{
        .unnamed_0 = .{ .mosi_io_num = c.CONFIG_NESTALGIE_SPI_PIN_MOSI },
        .unnamed_1 = .{ .miso_io_num = c.CONFIG_NESTALGIE_SPI_PIN_MISO },
        .sclk_io_num = c.CONFIG_NESTALGIE_SPI_PIN_SCLK,
        .unnamed_2 = .{ .quadwp_io_num = -1 },
        .unnamed_3 = .{ .quadhd_io_num = -1 },
        .max_transfer_sz = max_transfer_bytes,
    };
    try idf.check(c.spi_bus_initialize(host, &config, c.SPI_DMA_CH_AUTO));
}

/// Drives the chip select line high.
pub fn deselect(cs_pin: c_int) idf.Error!void {
    if (cs_pin == c.GPIO_NUM_NC) return;
    try idf.check(c.gpio_set_level(cs_pin, 1));
    try idf.check(c.gpio_set_direction(cs_pin, c.GPIO_MODE_OUTPUT));
}
