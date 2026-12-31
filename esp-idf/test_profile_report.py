import unittest

import profile_report as report

CAPTURE = """\
I (312) nestalgie: profiling at 1000 Hz, 24 frames deep, 256 samples per batch
e 4200aaaa 42000010
prof batch 1000 0 0
prof sample main 4200aaaa 4200bbbb 42000010
prof sample main 4200aaab 4200bbbb 42000010
\x1b[0;32mI (900) nestalgie: 30.0 FPS\x1b[0m
prof sample main 4200cccc 42000010\r
prof sample IDLE0 40370000
prof batch 1000 40 3
prof sample main 4200bbbb 42000010
prof sample main 4200bbbb"""

ADDR2LINE_OUTPUT = """\
0x4200aaaa
cpu.Nes6502(nes.Nes(Frontend)).read_u8
/repo/src/cpu.zig:352
nes.Nes(Frontend).tick
/repo/src/nes.zig:40
0x4200aaab
cpu.Nes6502(nes.Nes(Frontend)).read_u8
/repo/src/cpu.zig:353 (discriminator 2)
nes.Nes(Frontend).tick
/repo/src/nes.zig:40
0x4200bbbb
nes.Nes(Frontend).tick
/repo/src/nes.zig:41
0x4200cccc
ppu.PPU(nes.Nes(Frontend),Frontend).render
/repo/src/ppu.zig:?
0x42000010
app_main
/repo/esp-idf/src/main.zig:23
0x40370000
??
??:0
"""


class ProfileReportTest(unittest.TestCase):
    def setUp(self):
        self.capture = report.parse_capture(CAPTURE.splitlines(keepends=True))
        self.symbols = report.parse_addr2line(ADDR2LINE_OUTPUT, source_root="/repo")

    def test_parse_capture_skips_lines_cut_by_the_capture(self):
        self.assertEqual(len(self.capture.samples), 5)
        self.assertEqual(self.capture.rate_hz, 1000)
        self.assertEqual(self.capture.ticks_skipped_while_printing, 40)
        self.assertEqual(self.capture.ticks_dropped, 3)
        self.assertEqual(self.capture.samples[2].task, "main")
        self.assertEqual(self.capture.samples[2].addresses, (0x4200CCCC, 0x42000010))

    def test_parse_capture_keeps_spaces_in_task_names(self):
        capture = report.parse_capture(["prof sample Tmr Svc 4200aaaa 4200bbbb 42000010\n"])
        self.assertEqual(capture.samples, [report.Sample("Tmr Svc", (0x4200AAAA, 0x4200BBBB, 0x42000010))])

    def test_parse_capture_skips_a_name_longer_than_freertos_allows(self):
        capture = report.parse_capture(["prof sample main 4200I (900) nestalgie: 30.0 FPS 42000010\n"])
        self.assertEqual(capture.samples, [])

    def test_symbols_expand_inlined_frames_innermost_first(self):
        frames = self.symbols[0x4200AAAA]
        self.assertEqual([f.function for f in frames], ["cpu.Nes6502(..).read_u8", "nes.Nes(..).tick"])
        self.assertEqual(frames[0].location, "src/cpu.zig:352")
        self.assertEqual(self.symbols[0x40370000][0].function, "0x40370000")

    def test_function_profile_counts_self_and_total_once_per_sample(self):
        rows = report.function_profile(self.capture.samples, self.symbols)
        self.assertEqual(
            [(r.key, r.self_count, r.total_count) for r in rows],
            [
                ("cpu.Nes6502(..).read_u8", 2, 2),
                ("nes.Nes(..).tick", 1, 3),
                ("0x40370000", 1, 1),
                ("ppu.PPU(..).render", 1, 1),
                ("app_main", 0, 4),
            ],
        )

    def test_line_profile_separates_lines_of_the_same_function(self):
        rows = {r.key: r.self_count for r in report.line_profile(self.capture.samples, self.symbols)}
        self.assertEqual(rows["src/cpu.zig:352  cpu.Nes6502(..).read_u8"], 1)
        self.assertEqual(rows["src/cpu.zig:353  cpu.Nes6502(..).read_u8"], 1)
        self.assertEqual(sum(rows.values()), 5)

    def test_instruction_profile_names_the_function_holding_the_inlined_code(self):
        rows = {r.key: r.self_count for r in report.instruction_profile(self.capture.samples, self.symbols)}
        self.assertEqual(rows["4200aaaa  src/cpu.zig:352  nes.Nes(..).tick"], 1)

    def test_folded_stacks_start_at_the_task(self):
        self.assertEqual(
            report.folded_stacks(self.capture.samples, self.symbols),
            [
                "IDLE0;0x40370000 1",
                "main;app_main;nes.Nes(..).tick 1",
                "main;app_main;nes.Nes(..).tick;nes.Nes(..).tick;cpu.Nes6502(..).read_u8 2",
                "main;app_main;ppu.PPU(..).render 1",
            ],
        )


if __name__ == "__main__":
    unittest.main()
