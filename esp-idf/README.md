# Nestalgie on ESP32-S3

ESP-IDF v6.1.1 drives the build. `main/CMakeLists.txt` preprocesses the IDF headers listed in `main/zig_cimport.c` into a cImport bundle, runs the Espressif-fork Zig to build the frontend in `src/` as a static library, and hands that library to the IDF link. This directory is a Zig package of its own. It depends on the root `nestalgie` package through a path dependency, and the root build has no knowledge of IDF or Xtensa.

## Build

`mise.toml` sets `IDF_PATH`, `XTENSA_ZIG` and the IDF environment. Both paths default to locations under `$HOME/dev` and follow the shell environment when set there.

```sh
mise trust esp-idf/mise.toml
idf.py -C esp-idf build flash monitor
```

`-DZIG_OPTIMIZE=Debug` selects another Zig optimize mode.

`idf.py -C esp-idf menuconfig` sets the pins of the SPI bus shared by the LCD, the SD card and the touch controller under "Nestalgie SPI bus", the SD card CS pin under "Nestalgie SD card", the menu at boot under "Nestalgie game menu", the touch CS pin, orientation and swipe sensitivities under "Nestalgie touch", the other LCD pins, the backlight pin, the SPI pixel clock, the band height and the first and last visible lines under "Nestalgie LCD", and the MAX98357A pins, the requested sample rate and the I2S buffer size and count under "Nestalgie audio". `main/Kconfig.projbuild` holds the defaults, and the values reach Zig as `CONFIG_NESTALGIE_*` through the cImport bundle.

An existing `sdkconfig` or `build-profile/sdkconfig` takes precedence over `sdkconfig.defaults`. Apply a changed default to it with `menuconfig`, or delete the file to regenerate it from the defaults and lose local settings. Such a file keeps its pins and its console until it is updated. The wiring below needs "ST7789 RST GPIO" set to -1 and "Channel for console output" set to "USB Serial/JTAG Controller".

## Wiring

`main/Kconfig.projbuild` lists the default GPIO of every signal. Two pins of the LCD module need attention:

- The backlight pin (BL or LED) goes to GPIO44. The module needs a transistor behind this pin, because a GPIO cannot supply the backlight current.
- RST goes to 3V3 or EN. The firmware resets the panel with a command.

The console uses the USB port of the board through USB Serial/JTAG, which leaves GPIO43 and GPIO44 to the header.

The XPT2046 touch controller of the module shares the SPI bus:

- T_CS goes to GPIO43, T_CLK to SCLK, T_DIN to MOSI and T_DO to MISO.
- T_IRQ stays unconnected. The firmware reads the controller once per frame.
- A separate SDO pin of the LCD stays unconnected. The firmware never reads from the LCD, and its output could disturb the MISO line of the SD card and the touch controller.

## Touch

Dragging a finger right brightens the picture and dragging left dims it. Dragging up raises the volume and dragging down lowers it to silence. A drag changes only one of the two until the finger lifts. By default, a drag across half the screen width covers the full brightness range, and a drag across the full screen height covers the full volume range. "Brightness swipe sensitivity in percent" and "Volume swipe sensitivity in percent" under "Nestalgie touch" change these distances.

The firmware saves both levels in the `nvs` partition shortly after a drag and restores them at boot. `idf.py -C esp-idf erase-flash` removes them along with the firmware.

"Swap X and Y", "Mirror X" and "Mirror Y" under "Nestalgie touch" adapt the touch orientation to the module:

1. Set "Maximum log verbosity" to "Debug" under "Component config", "Log", "Log Level", and leave "Default log verbosity" at "Info". The firmware then logs the raw pressure, X and Y while the screen is touched. A default verbosity of "Debug" also logs every use of the SPI bus, which makes the emulator skip frames.
2. Drag horizontally. Enable "Swap X and Y" if the raw Y value changes, and disable it if the raw X value changes.
3. Enable "Mirror X" if the horizontal raw value decreases when dragging right, and "Mirror Y" if the vertical raw value decreases when dragging down.

## Pad

The firmware supports the 8BitDo Ultimate 3C+ Wireless Controller over Bluetooth LE as controller 1. Other devices are ignored. The XIAO ESP32S3 needs its antenna attached.

To pair the pad:

1. Move its mode switch to BT and press Home.
2. Hold its pair button for 3 seconds until the status LED blinks rapidly. The board needs no action, as long as no other pad is connected to it.

The pad reconnects on its own after the board restarts, and when Home turns the pad on again. The firmware remembers the last three pairings and forgets the oldest one when a new one needs the space. A pad that is paired again counts as a new one. `idf.py -C esp-idf erase-flash` removes all pairings.

| Pad | NES |
| --- | --- |
| A, Y | A |
| B, X | B |
| Minus | Select |
| Plus | Start |
| D-pad, left stick | D-pad |

The left stick is ignored while the D-pad is pressed. Minus and Plus together open the menu and resume the game. **Do not hold Minus and Plus for 5 seconds. This changes the dead zone setting of the pad.**

Losing the pad during a game opens the menu. It takes the firmware about 4 seconds to notice that the pad was turned off or is out of range.

`components/ble_pad` finds, pairs and connects the pad, and `src/pad_model.zig` decodes its reports. Without `CONFIG_BT_ENABLED`, the firmware builds without Bluetooth and never has a controller.

## Game

The SD card needs a FAT32 volume in its first partition. The firmware starts the first file of the root folder in directory order, which is usually the order in which the files were copied. While no game can be started from the card, the firmware logs the error on the console and tries again every second, so a card can be inserted at any time.

`src/SdCard.zig` mounts the card only while it lists a folder or reads a file, and once at boot before the LCD uses the shared bus. ROMs and file names are held in PSRAM.

### Menu

Minus and Plus on the pad open the menu during a game. "Open the game menu at boot" under "Nestalgie game menu" opens it instead of starting the first file. The starting folder of the menu is the root of the SD card. A separate build directory leaves `build/` and `sdkconfig` untouched. In `esp-idf`:

```sh
idf.py -B build-menu -DSDKCONFIG=build-menu/sdkconfig menuconfig
idf.py -B build-menu -DSDKCONFIG=build-menu/sdkconfig build flash monitor
```

A missing or unreadable card shows an error in the menu, and A reads the card again.

File names are read as UTF-8. An existing `sdkconfig` needs "API character encoding" under "Component config", "FAT Filesystem support" set to "API uses UTF-8 encoding". Without it, files with characters outside code page 437 in their name are listed by their 8.3 name.

## Test

`zig build test` in this directory runs the target-independent frontend logic on the host with upstream Zig. `python3 -m unittest` runs the tests of the Python scripts.

## Profile

`profiler.py` builds the firmware with `CONFIG_NESTALGIE_PROFILER` in `build-profile/`, flashes it, captures the console for the given duration and prints where CPU0 spends its time. `sdkconfig.profile` layers the profiler over `sdkconfig.defaults`, and `build-profile/sdkconfig` holds the result, so `build/` and `sdkconfig` stay untouched.

```sh
esp-idf/profiler.py 30s
esp-idf/profiler.py 30s --folded /tmp/nestalgie.folded
esp-idf/profiler.py --input esp-idf/build-profile/profile.log
```

The script symbolizes addresses with the ELF and toolchain recorded in `build-profile/project_description.json`, and resolves ROM functions with the ROM ELF in `ESP_ROM_ELF_DIR`. Each capture is saved to `build-profile/profile.log`, which `--input` analyzes again. The report has functions by self and total samples, source lines and instructions by self samples. Inlined functions count as their own frames, so the lines and functions of the core show through the few physical functions that `ReleaseFast` leaves. Instruction addresses match `xtensa-esp32s3-elf-objdump -d build-profile/nestalgie.elf`. `--folded` writes stacks for `flamegraph.pl`, `inferno-flamegraph` or speedscope.

`src/Profiler.zig` describes the sampling and the console format. `idf.py -B build-profile menuconfig` in this directory sets the sample rate, the backtrace depth and the batch size under "Nestalgie profiler".

## Benchmark

`benchmark.py` builds the firmware with `CONFIG_NESTALGIE_BENCHMARK` in `build-benchmark/`, flashes it, and prints the average and worst cycles per frame and the number of frames over the 60 FPS budget. A run takes a few minutes.

```sh
esp-idf/benchmark.py
```

`src/Benchmark.zig` defines the scenarios, which need the Super Mario Bros. ROM of `docs/output-checksum.md` as the first file of the SD card. The benchmark uses neither the LCD nor I2S, so the cycles exclude the LCD driver and audio output. The script regenerates `build-benchmark/sdkconfig` from `sdkconfig.defaults` and `sdkconfig.benchmark` on every build. Put configuration changes to measure in one of those files.
