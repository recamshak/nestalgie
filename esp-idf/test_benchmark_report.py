import unittest

from benchmark_report import read_report

WHOLE_REPORT = ["bench begin\n", "bench scenario  avg\r\n", "bench demo drawn  7963\r\n", "bench end\n"]
ROWS = ["scenario  avg", "demo drawn  7963"]


class BenchmarkReportTest(unittest.TestCase):
    def test_skips_a_report_whose_start_was_missed(self):
        self.assertEqual(read_report([*WHOLE_REPORT[2:], *WHOLE_REPORT]), ROWS)

    def test_restarts_when_a_report_is_cut_by_a_reset(self):
        self.assertEqual(read_report([*WHOLE_REPORT[:3], "ESP-ROM:esp32s3-20210327\n", *WHOLE_REPORT]), ROWS)

    def test_stops_reading_at_the_end_of_the_report(self):
        lines = iter([*WHOLE_REPORT, "next\n"])
        read_report(lines)
        self.assertEqual(next(lines), "next\n")

    def test_returns_none_without_a_whole_report(self):
        self.assertIsNone(read_report(WHOLE_REPORT[:-1]))


if __name__ == "__main__":
    unittest.main()
