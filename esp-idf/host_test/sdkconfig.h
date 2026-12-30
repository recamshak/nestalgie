/*
 * Configuration of the FatFs of ESP-IDF for the host tests, instead of the header that `idf.py` generates.
 * `main/fatfs_options.h` checks that the resulting FatFs options match those of the firmware.
 */
#pragma once
#define CONFIG_FATFS_VOLUME_COUNT 2
#define CONFIG_FATFS_CODEPAGE 437
#define CONFIG_FATFS_LFN_HEAP 1
#define CONFIG_FATFS_MAX_LFN 255
#define CONFIG_FATFS_API_ENCODING_UTF_8 1
#define CONFIG_FATFS_PER_FILE_CACHE 1
#define CONFIG_FATFS_USE_DYN_BUFFERS 1
#define CONFIG_FATFS_FS_LOCK 0
#define CONFIG_WL_SECTOR_SIZE 512
