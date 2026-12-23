import unittest

from benchmark_report import read_report

WHOLE_REPORT = ["bench begin\n", "bench scenario  avg\r\n", "bench demo drawn  7963\r\n", "bench end\n"]
ROWS = ["scenario  avg", "demo drawn  7963"]


class BenchmarkReportTest(unittest.TestCase):
    def test_skips_a_first_report_that_mixes_stale_and_new_lines(self):
        damaged_report = ["bench begin\n", "bench scenaribench begin\n", *WHOLE_REPORT[2:]]
        self.assertEqual(read_report([*damaged_report, *WHOLE_REPORT]), ROWS)

    def test_skips_a_first_report_whose_start_was_missed(self):
        self.assertEqual(read_report([*WHOLE_REPORT[2:], *WHOLE_REPORT]), ROWS)

    def test_stops_reading_at_the_end_of_the_report(self):
        lines = iter([*WHOLE_REPORT, *WHOLE_REPORT, "next\n"])
        self.assertEqual(read_report(lines), ROWS)
        self.assertEqual(next(lines), "next\n")

    def test_returns_none_without_a_second_whole_report(self):
        self.assertIsNone(read_report([*WHOLE_REPORT, *WHOLE_REPORT[:-1]]))


if __name__ == "__main__":
    unittest.main()
