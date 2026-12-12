from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-persistence/src/lib.rs"
FORBIDDEN = re.compile(r"""\b(?:captured_at_millis|sequence|start_millis|end_millis)\s+as\s+i64\b|row\.get::<_,\s*i64>\(\d+\)\?\s+as\s+u64\b""")


class CheckedHistoryBindingsTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: checked history bindings: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("params![snapshot.sequence as i64]", FORBIDDEN)
