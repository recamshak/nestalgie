/*
 * Umbrella for the Zig @cImport in src/idf.zig. Include an IDF header here to expose it to Zig.
 *
 * CMakeLists.txt preprocesses this file with the IDF cross compiler and the component's include
 * directories and definitions into zig_cimport_bundle.h. Zig's translate-c then parses that bundle,
 * so it never resolves newlib wrappers, #include_next or Xtensa predefined macros itself.
 *
 * The file is also compiled as the component's only source. IDF needs one to give the component
 * a real library whose include directories and definitions CMake can read.
 */
#include "esp_err.h"
#include "esp_log.h"
#include "esp_log_color.h"
#include "esp_system.h"
#include "esp_timer.h"
