"""Long-running report children need bounded full-duplex I/O and an owner."""
from pathlib import Path
import re
import unittest


REPORTS = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports"
UNMANAGED = re.compile(r"\.\s*(?:spawn|wait_with_output)\s*\(|\baetower-lsof-")


class ReportCommands(unittest.TestCase):
    def test_no_unmanaged_children(self):
        for name in ("repository_scorecard.rs", "process/resources.rs"):
            source = (REPORTS / name).read_text()
            with self.subTest(file=name):
                lines = [1 + source.count("\n", 0, m.start()) for m in UNMANAGED.finditer(source)]
                self.assertFalse(lines, f"{name}:{lines}: use command::capture")
                self.assertIn("command::capture(", source)

    def test_negative_control(self):
        for expr in (".spawn ()?", "child.wait_with_output()", '"aetower-lsof-file"'):
            self.assertRegex(expr, UNMANAGED)
