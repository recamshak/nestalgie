//! LCD backlight, dimmed by an LEDC PWM signal on the transistor behind the module's backlight pin.
const idf = @import("idf.zig");
const brightness = @import("brightness.zig");
const c = idf.c;

const speed_mode = c.LEDC_LOW_SPEED_MODE;
const timer = c.LEDC_TIMER_0;
const channel = c.LEDC_CHANNEL_0;

/// Far above visible flicker, and slow enough for the transistor to follow the shortest pulse.
const pwm_frequency_hz = 5_000;
const duty_resolution = c.LEDC_TIMER_10_BIT;
const full_duty = 1 << duty_resolution;

pub fn init(brightness_percent: u8) idf.Error!void {
    const timer_config: c.ledc_timer_config_t = .{
        .speed_mode = speed_mode,
        .duty_resolution = duty_resolution,
        .timer_num = timer,
        .freq_hz = pwm_frequency_hz,
        .clk_cfg = c.LEDC_AUTO_CLK,
    };
    try idf.check(c.ledc_timer_config(&timer_config));

    const channel_config: idf.LedcChannelConfig = .{
        .gpio_num = c.CONFIG_NESTALGIE_LCD_PIN_BACKLIGHT,
        .speed_mode = speed_mode,
        .channel = channel,
        .timer_sel = timer,
        .duty = brightness.pwmDuty(brightness_percent, full_duty),
    };
    try idf.check(c.ledc_channel_config(@ptrCast(&channel_config)));
}

pub fn setBrightness(brightness_percent: u8) idf.Error!void {
    try idf.check(c.ledc_set_duty(speed_mode, channel, brightness.pwmDuty(brightness_percent, full_duty)));
    try idf.check(c.ledc_update_duty(speed_mode, channel));
}
