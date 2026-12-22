"""Builds and flashes a firmware variant in its own build directory, and reads the console of the board."""

import os
import subprocess
import sys
import time

import serial
from serial.tools import list_ports

PROJECT_DIR = os.path.dirname(os.path.abspath(__file__))
ESPRESSIF_USB_VID = 0x303A


def add_arguments(parser):
    parser.add_argument("-p", "--port", default=os.environ.get("ESPPORT"), help="serial port, found by USB vendor ID when omitted")
    parser.add_argument("--rom", help="iNES ROM, relative to esp-idf/. CMake caches it in the build directory.")
    parser.add_argument("--no-flash", action="store_true", help="capture from the firmware this script flashed last")


def build_and_flash(port, rom, build_dir, sdkconfig_overlay):
    """Layers `sdkconfig_overlay` over `sdkconfig.defaults`. The regular `build/` and `sdkconfig` stay untouched."""
    command = [
        "idf.py", "-C", PROJECT_DIR, "-B", build_dir,
        f"-DSDKCONFIG={os.path.join(build_dir, 'sdkconfig')}",
        f"-DSDKCONFIG_DEFAULTS=sdkconfig.defaults;{sdkconfig_overlay}",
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


def read_lines(port, duration):
    """Yields each complete console line with its newline until `duration` seconds have passed."""
    with open_without_reset(port) as connection:
        deadline = time.monotonic() + duration
        partial_line = b""
        while time.monotonic() < deadline:
            received = partial_line + connection.read(connection.in_waiting or 1)
            *lines, partial_line = received.split(b"\n")
            for line in lines:
                yield line.decode("utf-8", errors="replace") + "\n"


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
