"""Extracts the report that `src/Benchmark.zig` repeats on the console."""

PREFIX = "bench "


def read_report(lines):
    """Consumes `lines` up to the end of the first whole report and returns its rows, or None without a whole report."""
    rows = None
    for line in lines:
        line = line.strip()
        if line == "bench begin":
            rows = []
        elif rows is None:
            continue
        elif line == "bench end":
            return rows
        elif line.startswith(PREFIX):
            rows.append(line.removeprefix(PREFIX))
    return None
