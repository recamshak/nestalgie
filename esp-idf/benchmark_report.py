"""Extracts the report that `src/Benchmark.zig` repeats on the console."""

PREFIX = "bench "


def read_report(lines):
    """Returns the rows of the first report that follows the end of another one, or None without such a report.

    The USB console drops output while no host reads it, so the first report can mix stale and new lines.
    """
    rows = None
    first_report_ended = False
    for line in lines:
        line = line.strip()
        if not line.startswith(PREFIX):
            continue
        row = line.removeprefix(PREFIX)
        if row == "begin":
            rows = []
        elif row == "end":
            if first_report_ended and rows is not None:
                return rows
            first_report_ended = True
            rows = None
        elif rows is not None:
            rows.append(row)
    return None
