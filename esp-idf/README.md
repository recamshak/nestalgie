# Nestalgie on ESP32-S3

ESP-IDF drives the build. `main/CMakeLists.txt` preprocesses the IDF headers listed in `main/zig_cimport.c` into a cImport bundle, runs the Espressif-fork Zig to build the frontend in `src/` as a static library, and hands that library to the IDF link. This directory is a Zig package of its own. It depends on the root `nestalgie` package through a path dependency, and the root build has no knowledge of IDF or Xtensa.

## Build

`mise.toml` sets `IDF_PATH`, `XTENSA_ZIG` and the IDF environment. Both paths default to locations under `$HOME/dev` and follow the shell environment when set there.

```sh
mise trust esp-idf/mise.toml
idf.py -C esp-idf -DROM=../roms/smb.nes build flash monitor
```

`ROM` is an iNES file, relative to `esp-idf/`, embedded into the firmware. CMake caches it, so later builds keep the same ROM until another `-DROM` is given. `-DZIG_OPTIMIZE=Debug` selects another Zig optimize mode.

`idf.py -C esp-idf menuconfig` sets the LCD pins, the SPI pixel clock and the band height under "Nestalgie LCD", and the MAX98357A pins, the requested sample rate and the I2S buffer size and count under "Nestalgie audio". `main/Kconfig.projbuild` holds the defaults, and the values reach Zig as `CONFIG_NESTALGIE_*` through the cImport bundle.

## Test

`zig build test` in this directory runs the target-independent frontend logic on the host with upstream Zig.
