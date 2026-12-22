#!/usr/bin/env python3
"""Builds and flashes the firmware with the sampling profiler, captures its samples and prints where time goes.

The firmware builds in its own build directory with `sdkconfig.profile` layered over `sdkconfig.defaults`, so the
regular `build/` and `sdkconfig` stay untouched.
"""

import argparse
import glob
import json
import os
import re
import sys

import board
import profile_report

BUILD_DIR = os.path.join(board.PROJECT_DIR, "build-profile")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("duration", type=parse_duration, nargs="?", help="capture length such as 30, 30s or 2m")
    board.add_arguments(parser)
    parser.add_argument("--input", help="analyze a saved capture instead of running the board")
    parser.add_argument("--top", type=int, default=40, help="rows per table")
    parser.add_argument("--folded", help="also write folded stacks for flamegraph.pl, inferno or speedscope")
    args = parser.parse_args()
    if args.input is None and args.duration is None:
        parser.error("a duration is required unless --input is given")

    if args.input:
        with open(args.input, encoding="utf-8", errors="replace") as capture_file:
            lines = capture_file.readlines()
    else:
        port = args.port or board.find_port()
        if not args.no_flash:
            board.build_and_flash(port, args.rom, BUILD_DIR, "sdkconfig.profile")
        capture_path = os.path.join(BUILD_DIR, "profile.log")
        lines = capture(port, args.duration, capture_path)
        print(f"Saved the capture to {capture_path}", file=sys.stderr)

    capture_result = profile_report.parse_capture(lines)
    if not capture_result.samples:
        sys.exit("No samples captured. Is CONFIG_NESTALGIE_PROFILER enabled in this build?")
    elfs, addr2line = firmware_elfs()
    addresses = {a for sample in capture_result.samples for a in sample.addresses}
    symbols = profile_report.symbolize(addresses, elfs, addr2line)
    print(profile_report.format_report(capture_result, symbols, args.top))
    if args.folded:
        with open(args.folded, "w", encoding="utf-8") as folded_file:
            folded_file.writelines(line + "\n" for line in profile_report.folded_stacks(capture_result.samples, symbols))


def parse_duration(text):
    match = re.fullmatch(r"(\d+(?:\.\d+)?)(s|m)?", text)
    if not match:
        raise argparse.ArgumentTypeError(f"invalid duration {text!r}")
    return float(match[1]) * (60 if match[2] == "m" else 1)


def capture(port, duration, capture_path):
    lines = list(board.read_lines(port, duration))
    with open(capture_path, "w", encoding="utf-8") as capture_file:
        capture_file.writelines(lines)
    return lines


def firmware_elfs():
    """Returns the app ELF that IDF records for the build directory, followed by the chip ROM ELF from the IDF tools
    when `ESP_ROM_ELF_DIR` is set, and the addr2line of the IDF toolchain."""
    description_path = os.path.join(BUILD_DIR, "project_description.json")
    try:
        with open(description_path, encoding="utf-8") as description_file:
            description = json.load(description_file)
    except FileNotFoundError:
        sys.exit(f"{description_path} is missing. Build the firmware first.")
    elfs = [os.path.join(description["build_dir"], description["app_elf"])]
    if rom_elf_dir := os.environ.get("ESP_ROM_ELF_DIR"):
        # The S3 ROM has a single revision. A chip with several would need the revision the board reports.
        elfs += sorted(glob.glob(os.path.join(rom_elf_dir, f"{description['target']}_rev*_rom.elf")))[:1]
    return elfs, description["monitor_toolprefix"] + "addr2line"


if __name__ == "__main__":
    main()
