/*
 * The FatFs options that affect the behavior of `src/fat_files.zig` and depend on the configuration.
 * The firmware and the host tests both include this file, so neither builds with other values.
 */
#pragma once
#include "ff.h"

#if FF_CODE_PAGE != 437 || FF_USE_LFN != 3 || FF_MAX_LFN != 255 || FF_LFN_UNICODE != 2 || FF_MIN_SS != 512 || FF_MAX_SS != 512 \
    || FF_FS_TINY != 0 || FF_USE_DYN_BUFFER != 1 || FF_FS_LOCK != 0
#error "The FatFs options differ from main/fatfs_options.h. Apply sdkconfig.defaults to sdkconfig, or change the options in main/fatfs_options.h and host_test/sdkconfig.h too."
#endif
