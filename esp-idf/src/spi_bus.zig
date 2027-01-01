//! The SPI bus shared by the LCD, the SD card and the touch controller.
const idf = @import("idf.zig");
const c = idf.c;

pub const host = c.SPI2_HOST;

const unused_pin = -1;

pub fn init(max_transfer_bytes: c_int) idf.Error!void {
    // A device whose driver has not started yet must not react to the traffic of the others.
    try deselect(c.CONFIG_NESTALGIE_LCD_PIN_CS);
    try deselect(c.CONFIG_NESTALGIE_SD_PIN_CS);
    try deselect(c.CONFIG_NESTALGIE_TOUCH_PIN_CS);

    const config: c.spi_bus_config_t = .{
        .unnamed_0 = .{ .iocfg = .{
            c.CONFIG_NESTALGIE_SPI_PIN_MOSI,
            c.CONFIG_NESTALGIE_SPI_PIN_MISO,
            c.CONFIG_NESTALGIE_SPI_PIN_SCLK,
        } ++ @as([6]c_int, @splat(unused_pin)) },
        .max_transfer_sz = max_transfer_bytes,
    };
    try idf.check(c.spi_bus_initialize(host, &config, c.SPI_DMA_CH_AUTO));
    // No device drives MISO while none is selected. If the line stays low then, the SDSPI driver takes the card for busy and waits 40 ms.
    try idf.check(c.gpio_pullup_en(c.CONFIG_NESTALGIE_SPI_PIN_MISO));
}

/// Drives the chip select line high.
pub fn deselect(cs_pin: c_int) idf.Error!void {
    if (cs_pin == c.GPIO_NUM_NC) return;
    try idf.check(c.gpio_set_level(cs_pin, 1));
    try idf.check(c.gpio_set_direction(cs_pin, c.GPIO_MODE_OUTPUT));
}
