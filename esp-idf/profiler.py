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
import subprocess
import sys
import time

import serial
from serial.tools import list_ports

import profile_report

PROJECT_DIR = os.path.dirname(os.path.abspath(__file__))
BUILD_DIR = os.path.join(PROJECT_DIR, "build-profile")
ESPRESSIF_USB_VID = 0x303A


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("duration", type=parse_duration, nargs="?", help="capture length such as 30, 30s or 2m")
    parser.add_argument("-p", "--port", default=os.environ.get("ESPPORT"), help="serial port, found by USB vendor ID when omitted")
    parser.add_argument("--rom", help="iNES ROM, relative to esp-idf/. CMake caches it in the build directory.")
    parser.add_argument("--no-flash", action="store_true", help="capture from the firmware this script flashed last")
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
        port = args.port or find_port()
        if not args.no_flash:
            build_and_flash(port, args.rom)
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


def build_and_flash(port, rom):
    command = [
        "idf.py", "-C", PROJECT_DIR, "-B", BUILD_DIR,
        f"-DSDKCONFIG={os.path.join(BUILD_DIR, 'sdkconfig')}",
        "-DSDKCONFIG_DEFAULTS=sdkconfig.defaults;sdkconfig.profile",
    ]
    if rom:
        command.append(f"-DROM={rom}")
    if subprocess.run([*command, "-p", port, "build", "flash"], stdout=sys.stderr).returncode != 0:
        sys.exit("idf.py build flash failed")


def find_port():
    ports = [p.device for p in list_ports.comports() if p.vid == ESPRESSIF_USB_VID]
    if not ports:
        sys.exit("No Espressif serial port found. Pass --port.")
    return ports[0]


def capture(port, duration, capture_path):
    connection = open_without_reset(port)
    received = bytearray()
    deadline = time.monotonic() + duration
    with connection:
        while time.monotonic() < deadline:
            received += connection.read(connection.in_waiting or 1)
    with open(capture_path, "wb") as capture_file:
        capture_file.write(received)
    return received.decode("utf-8", errors="replace").splitlines(keepends=True)


def open_without_reset(port):
    """Leaves DTR and RTS low, which would otherwise reset the chip. The USB Serial/JTAG port re-enumerates after
    the reset that ends flashing, so opening retries for a few seconds."""
    connection = serial.Serial()
    connection.port = port
    connection.baudrate = 115200
    connection.timeout = 0.2
    connection.dtr = False
    connection.rts = False
    deadline = time.monotonic() + 5
    while True:
        try:
            connection.open()
            return connection
        except serial.SerialException:
            if time.monotonic() > deadline:
                raise
            time.sleep(0.1)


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
