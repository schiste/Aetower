from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-persistence/src/lib.rs"
FORBIDDEN = re.compile(r"""candidate\.(?:captured_at_millis|sequence)\s+as\s+i64""")


class QuarantineBindingsTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: quarantine bindings: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("candidate.sequence as i64", FORBIDDEN)
