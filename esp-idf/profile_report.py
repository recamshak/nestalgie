"""Parses the `prof` console lines of `src/Profiler.zig`, symbolizes them and aggregates them into reports."""

import os
import re
import subprocess
from collections import Counter
from dataclasses import dataclass

ANSI_ESCAPE = re.compile(r"\x1b\[[0-9;]*m")
DISCRIMINATOR = re.compile(r" \(discriminator \d+\)$")
UNKNOWN = "??"
BATCH_LINE = re.compile(r"prof batch (\d+) (\d+) (\d+)$")
# CONFIG_FREERTOS_MAX_TASK_NAME_LEN is 16 with the terminator. The limit rejects most samples mixed with other output.
SAMPLE_LINE = re.compile(r"prof sample (.{1,15}?)((?: [0-9a-f]{8})+)$")


@dataclass(frozen=True)
class Sample:
    task: str
    addresses: tuple[int, ...]


@dataclass
class Capture:
    samples: list[Sample]
    rate_hz: int | None
    ticks_skipped_while_printing: int
    ticks_dropped: int


@dataclass(frozen=True)
class Frame:
    function: str
    location: str


@dataclass
class Row:
    key: str
    self_count: int
    total_count: int


def parse_capture(lines):
    """Skips the line without a newline that ends a capture cut short."""
    capture = Capture([], None, 0, 0)
    for line in lines:
        if not line.endswith("\n"):
            continue
        line = ANSI_ESCAPE.sub("", line).strip()
        if batch := BATCH_LINE.match(line):
            capture.rate_hz = int(batch[1])
            capture.ticks_skipped_while_printing += int(batch[2])
            capture.ticks_dropped += int(batch[3])
        elif sample := SAMPLE_LINE.match(line):
            capture.samples.append(Sample(sample[1], tuple(int(a, 16) for a in sample[2].split())))
    return capture


def symbolize(addresses, elfs, addr2line):
    """Maps each address to its frames, innermost inlined function first. Each ELF in turn resolves the addresses
    that the previous ones could not, so the ROM ELF resolves ROM functions."""
    source_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    symbols = {}
    unresolved = sorted(addresses)
    for elf in elfs:
        query = "\n".join(f"{a:#x}" for a in unresolved)
        result = subprocess.run([addr2line, "-e", elf, "-a", "-f", "-i", "-C"], input=query, capture_output=True, text=True, check=True)
        symbols.update(parse_addr2line(result.stdout, source_root))
        unresolved = [a for a in unresolved if symbols[a][0].location == UNKNOWN]
        if not unresolved:
            break
    return symbols


def parse_addr2line(output, source_root):
    """Reads `addr2line -a -f -i` output, where each address line is followed by function and location line pairs."""
    symbols = {}
    frames = None
    lines = output.splitlines()
    index = 0
    while index < len(lines):
        if re.fullmatch(r"0x[0-9a-f]+", lines[index]):
            address = int(lines[index], 16)
            frames = symbols[address] = []
            index += 1
            continue
        function, location = lines[index], lines[index + 1]
        index += 2
        if function == UNKNOWN:
            frames.append(Frame(f"{address:#010x}", UNKNOWN))
        else:
            frames.append(Frame(collapse_type_arguments(function), shorten_path(location, source_root)))
    return symbols


def collapse_type_arguments(function):
    """Turns `cpu.Nes6502(nes.Nes(Frontend)).read_u8` into `cpu.Nes6502(..).read_u8`."""
    collapsed = []
    depth = 0
    for char in function:
        if char == "(":
            if depth == 0:
                collapsed.append("(..)")
            depth += 1
        elif char == ")":
            depth -= 1
        elif depth == 0:
            collapsed.append(char)
    return "".join(collapsed)


def shorten_path(location, source_root):
    """Drops the discriminator, which tells apart basic blocks of the same line."""
    path, _, line = DISCRIMINATOR.sub("", location).rpartition(":")
    if path.startswith(source_root + os.sep):
        path = os.path.relpath(path, source_root)
    else:
        path = os.path.join(*path.split(os.sep)[-2:])
    return f"{path}:{line}"


def logical_stack(sample, symbols):
    """Frames of a sample, innermost first, with inlined functions expanded."""
    return [frame for address in sample.addresses for frame in symbols[address]]


def function_profile(samples, symbols):
    """Self counts the innermost function of each sample. Total counts every function on the stack once per sample."""
    self_counts = Counter()
    total_counts = Counter()
    for sample in samples:
        stack = logical_stack(sample, symbols)
        self_counts[stack[0].function] += 1
        total_counts.update({frame.function for frame in stack})
    return sorted_rows(self_counts, total_counts)


def line_profile(samples, symbols):
    counts = Counter()
    for sample in samples:
        leaf = logical_stack(sample, symbols)[0]
        counts[f"{leaf.location}  {leaf.function}"] += 1
    return sorted_rows(counts, counts)


def instruction_profile(samples, symbols):
    """Interrupted instructions with the function that holds them after inlining, to read against the disassembly."""
    counts = Counter()
    for sample in samples:
        frames = symbols[sample.addresses[0]]
        counts[f"{sample.addresses[0]:08x}  {frames[0].location}  {frames[-1].function}"] += 1
    return sorted_rows(counts, counts)


def sorted_rows(self_counts, total_counts):
    rows = [Row(key, self_counts[key], total_counts[key]) for key in total_counts]
    return sorted(rows, key=lambda row: (-row.self_count, -row.total_count, row.key))


def folded_stacks(samples, symbols):
    """Stacks in the folded format of flamegraph.pl, inferno and speedscope, rooted at the task."""
    counts = Counter()
    for sample in samples:
        frames = [frame.function for frame in reversed(logical_stack(sample, symbols))]
        counts[";".join([sample.task, *frames])] += 1
    return [f"{stack} {count}" for stack, count in sorted(counts.items())]


def format_report(capture, symbols, top):
    samples = capture.samples
    count = len(samples)
    tasks = Counter(sample.task for sample in samples)
    lines = [
        f"{count} samples at {capture.rate_hz or '?'} Hz. Printing skipped {capture.ticks_skipped_while_printing} ticks.",
        "Tasks: " + ", ".join(f"{task} {n / count:.1%}" for task, n in tasks.most_common()),
    ]
    if capture.ticks_dropped:
        lines.insert(1, f"Warning: {capture.ticks_dropped} ticks dropped while both batches were full, which biases "
                        "the profile. Raise CONFIG_NESTALGIE_PROFILER_BATCH_SAMPLES.")

    def table(title, rows, columns, with_total):
        header = f"{'self':>7} {'self%':>6}" + (f" {'total%':>6}" if with_total else "")
        lines.extend(["", title, f"{header}  {columns}"])
        for row in rows[:top]:
            total = f" {row.total_count / count:>6.1%}" if with_total else ""
            lines.append(f"{row.self_count:>7} {row.self_count / count:>6.1%}{total}  {row.key}")

    functions = function_profile(samples, symbols)
    table("Functions by self samples", functions, "function", with_total=True)
    table("Functions by total samples", sorted(functions, key=lambda row: (-row.total_count, row.key)), "function", with_total=True)
    table("Source lines by self samples", line_profile(samples, symbols), "line  function", with_total=False)
    table("Instructions by self samples", instruction_profile(samples, symbols), "address  line  function", with_total=False)
    return "\n".join(lines)
