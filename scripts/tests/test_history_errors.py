"""A failed migration or writer barrier cannot masquerade as success."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-persistence/src/lib.rs"
DISCARD = re.compile(
    r"let\s+_\s*=\s*(?:self\.writer\.flush\(|\w+\.execute(?:_batch)?\(\s*\"ALTER\s+TABLE)"
)


class HistoryErrorChecks(unittest.TestCase):
    def test_writer_and_schema_failures(self):
        code = SOURCE.read_text().split("#[cfg(test)]\nmod tests")[0]
        self.assertFalse(lines := [1 + code.count("\n", 0, m.start()) for m in DISCARD.finditer(code)],
                         f"Handle history errors at lib.rs:{lines}")

    def test_regressions(self):
        for violation in ("let _ = self.writer.flush();", 'let _ = conn.execute(\n"ALTER TABLE snapshots'):
            self.assertRegex(violation, DISCARD)
        self.assertNotRegex("self.writer.flush()?;", DISCARD)
