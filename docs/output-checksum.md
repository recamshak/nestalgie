# Output checksum

`zig build checksum` runs an iNES ROM headless with scripted controller input. It prints a checksum of every drawn pixel and every audio sample handed to the frontend, and the total CPU cycles. A performance change to the core keeps both values.

```sh
zig build checksum -- roms/smb.nes 6000
```

The arguments are the ROM path, relative to the current directory, and the number of frames. `-Doptimize=ReleaseFast` shortens long runs and gives the same result.

`src/frontend/checksum/frontend.zig` defines what is hashed and in which order. `src/smb_input_script.zig` defines the controller input. A change to either one, or to the sample rate in `src/frontend/checksum/main.zig`, can require new baseline values.

## Super Mario Bros. baseline

ROMs are not tracked in git. The baseline ROM has SHA-256 `f61548fdf1670cffefcc4f0b7bdcdd9eaba0c226e3b74f8666071496988248de`.

| Frames | Checksum           | CPU cycles |
| ------ | ------------------ | ---------- |
| 600    | `f8126655764a7374` | 17868309   |
| 6000   | `e18d309b944a8364` | 178683029  |

The first 6000 frames hold gameplay up to about frame 2800, then the title screen and demo.

A change that corrects emulation behavior can change these values. Update the table in the same commit.
