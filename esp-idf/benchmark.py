#!/usr/bin/env python3
"""Builds and flashes the headless benchmark firmware and prints its cycles per frame.

`src/Benchmark.zig` defines the scenarios. They need the Super Mario Bros. ROM as the first file of the SD card.
"""

import argparse
import contextlib
import os
import sys

import benchmark_report
import board

BUILD_DIR = os.path.join(board.PROJECT_DIR, "build-benchmark")
TIMEOUT_S = 300


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    board.add_arguments(parser)
    args = parser.parse_args()

    port = args.port or board.find_port()
    if not args.no_flash:
        discard_sdkconfig()
        board.build_and_flash(port, BUILD_DIR, "sdkconfig.benchmark")
    rows = benchmark_report.read_report(echo(board.read_lines(port, TIMEOUT_S)))
    if rows is None:
        sys.exit(f"No benchmark report within {TIMEOUT_S} s. Is this the benchmark firmware?")
    print("\n".join(rows))


def discard_sdkconfig():
    """An existing sdkconfig takes precedence over changed defaults, which would benchmark an outdated configuration."""
    with contextlib.suppress(FileNotFoundError):
        os.remove(os.path.join(BUILD_DIR, "sdkconfig"))


def echo(lines):
    for line in lines:
        sys.stderr.write(line)
        yield line


if __name__ == "__main__":
    main()
