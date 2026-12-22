/*
 * Umbrella for the C declarations in src/idf.zig. Include an IDF header here to expose it to Zig.
 *
 * CMakeLists.txt preprocesses this file with the IDF cross compiler and the component's include
 * directories and definitions into zig_cimport_bundle.h. Zig's translate-c then parses that bundle,
 * so it never resolves newlib wrappers, #include_next or Xtensa predefined macros itself.
 *
 * The file is also compiled as the component's only source. IDF needs one to give the component
 * a real library whose include directories and definitions CMake can read.
 */
#include "driver/i2s_std.h"
#include "driver/spi_master.h"
#include "esp_cpu_utils.h"
#include "esp_debug_helpers.h"
#include "esp_err.h"
#include "esp_lcd_panel_io.h"
#include "esp_lcd_panel_ops.h"
#include "esp_lcd_panel_st7789.h"
#include "esp_log.h"
#include "esp_log_color.h"
#include "esp_memory_utils.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "xtensa_context.h"
#include <stdio.h>

/* src/idf.zig declares Zig copies of these structs because translate-c cannot lay out their bitfields.
 * The Zig side asserts the same sizes. The checks run in the component build only, because translate-c
 * cannot take the size of the opaque types it produces for them. */
#ifndef ZIG_CIMPORT_BUNDLE
_Static_assert(sizeof(esp_lcd_panel_io_spi_config_t) == 44, "update idf.LcdPanelIoSpiConfig");
_Static_assert(sizeof(esp_lcd_panel_dev_config_t) == 24, "update idf.LcdPanelDevConfig");
_Static_assert(sizeof(i2s_std_config_t) == 72, "update idf.I2sStdConfig");
#endif
