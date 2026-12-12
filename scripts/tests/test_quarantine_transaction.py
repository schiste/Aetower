from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-persistence/src/lib.rs"
FORBIDDEN = re.compile(r"""(?s)fn\s+quarantine_row\s*\([^{}]*\)\s*->\s*Result[^{]*\{(?!(?:(?!\n    \}).)*?\.unchecked_transaction\(\)(?:(?!\n    \}).)*?DELETE FROM snapshots(?:(?!\n    \}).)*?if claimed == 0(?:(?!\n    \}).)*?INSERT INTO snapshot_quarantine(?:(?!\n    \}).)*?tx\.commit\(\))""")


class QuarantineTransactionTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: quarantine transaction: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("fn quarantine_row() -> Result<(), String> { insert(); delete(); }", FORBIDDEN)
