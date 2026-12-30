/*
 * Umbrella for the C declarations in src/idf.zig. Include an IDF header here to expose it to Zig.
 *
 * CMakeLists.txt preprocesses this file with the IDF cross compiler and the component's include
 * directories and definitions into zig_cimport_bundle.h. Zig's translate-c then parses that bundle,
 * so it never resolves C library wrappers, #include_next or Xtensa predefined macros itself.
 *
 * The file is also compiled as the component's only source. IDF needs one to give the component
 * a real library whose include directories and definitions CMake can read.
 */
#ifdef ZIG_CIMPORT_BUNDLE
/* ff.h includes sys/time.h, whose bintime_shift translate-c turns into Zig that does not compile.
 * Defining the include guard leaves the header out of the bundle. */
#define _SYS_TIME_H_
/* translate-c rejects the GCC malloc attribute that names a deallocator. */
#include <sys/cdefs.h>
#undef __malloc_like_with_free
#define __malloc_like_with_free(free, free_arg)
#endif
#include "ble_pad.h"
#include "driver/gpio.h"
#include "driver/i2s_std.h"
#include "driver/ledc.h"
#include "driver/sdspi_host.h"
#include "driver/spi_master.h"
#include "diskio_impl.h"
#include "esp_cpu_utils.h"
#include "esp_debug_helpers.h"
#include "esp_err.h"
#include "esp_heap_caps.h"
#include "esp_lcd_panel_io.h"
#include "esp_lcd_panel_ops.h"
#include "esp_lcd_panel_st7789.h"
#include "esp_log.h"
#include "esp_log_color.h"
#include "esp_memory_utils.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "fatfs_options.h"
#include "ff.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "nvs.h"
#include "nvs_flash.h"
#include "sdmmc_cmd.h"
#include "xtensa_context.h"
#include <stddef.h>
#include <stdio.h>

/* src/idf.zig declares Zig copies of these structs because translate-c cannot lay out their bitfields.
 * The Zig side asserts the same sizes and offsets. Equal sizes alone would not reveal reordered fields.
 * The checks run in the component build only, because translate-c cannot take the size of the opaque
 * types it produces for them. */
#ifndef ZIG_CIMPORT_BUNDLE
_Static_assert(sizeof(esp_lcd_panel_io_spi_config_t) == 44, "update idf.LcdPanelIoSpiConfig");
_Static_assert(offsetof(esp_lcd_panel_io_spi_config_t, flags) == 40, "update idf.LcdPanelIoSpiConfig");
_Static_assert(sizeof(esp_lcd_panel_dev_config_t) == 24, "update idf.LcdPanelDevConfig");
_Static_assert(offsetof(esp_lcd_panel_dev_config_t, reset_gpio_num) == 12, "update idf.LcdPanelDevConfig");
_Static_assert(offsetof(esp_lcd_panel_dev_config_t, flags) == 20, "update idf.LcdPanelDevConfig");
_Static_assert(sizeof(i2s_std_config_t) == 72, "update idf.I2sStdConfig");
_Static_assert(offsetof(i2s_std_config_t, gpio_cfg) == 48, "update idf.I2sStdConfig");
_Static_assert(sizeof(ledc_channel_config_t) == 40, "update idf.LedcChannelConfig");
_Static_assert(offsetof(ledc_channel_config_t, flags) == 32, "update idf.LedcChannelConfig");
_Static_assert(sizeof(sdmmc_card_t) == 204, "update idf.SdmmcCard");
#endif
