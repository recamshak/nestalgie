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

`zig build test` in this directory runs the target-independent frontend logic on the host with upstream Zig. `python3 -m unittest` runs the tests of the Python scripts.

## Profile

`profiler.py` builds the firmware with `CONFIG_NESTALGIE_PROFILER` in `build-profile/`, flashes it, captures the console for the given duration and prints where CPU0 spends its time. `sdkconfig.profile` layers the profiler and a USB Serial/JTAG console over `sdkconfig.defaults`, and `build-profile/sdkconfig` holds the result, so `build/` and `sdkconfig` stay untouched.

```sh
esp-idf/profiler.py --rom ../roms/smb.nes 30s
esp-idf/profiler.py 30s --folded /tmp/nestalgie.folded
esp-idf/profiler.py --input esp-idf/build-profile/profile.log
```

`--rom` is needed on the first run only, because CMake caches it. The script symbolizes addresses with the ELF and toolchain recorded in `build-profile/project_description.json`, and resolves ROM functions with the ROM ELF in `ESP_ROM_ELF_DIR`. Each capture is saved to `build-profile/profile.log`, which `--input` analyzes again. The report has functions by self and total samples, source lines and instructions by self samples. Inlined functions count as their own frames, so the lines and functions of the core show through the few physical functions that `ReleaseFast` leaves. Instruction addresses match `xtensa-esp32s3-elf-objdump -d build-profile/nestalgie.elf`. `--folded` writes stacks for `flamegraph.pl`, `inferno-flamegraph` or speedscope.

`src/Profiler.zig` describes the sampling and the console format. `idf.py -B build-profile menuconfig` in this directory sets the sample rate, the backtrace depth and the batch size under "Nestalgie profiler".

## Benchmark

`benchmark.py` builds the firmware with `CONFIG_NESTALGIE_BENCHMARK` in `build-benchmark/`, flashes it, captures the result after about two and a half minutes and prints the average and worst cycles per frame and the number of frames over the budget of 4.0 M cycles. That budget is 60 FPS at 240 MHz.

```sh
esp-idf/benchmark.py --rom ../roms/smb.nes
```

`--rom` is needed on the first run only. `src/Benchmark.zig` defines the scenarios, which need the Super Mario Bros. ROM of `docs/output-checksum.md`. The benchmark uses neither the LCD nor I2S, so the cycles exclude the LCD driver and audio output. The script regenerates `build-benchmark/sdkconfig` from `sdkconfig.defaults` and `sdkconfig.benchmark` on every build. Put configuration changes to measure in one of those files.
