"""Catch unchecked wire lengths in the local Docker/Chromium HTTP reader."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src/adapters.rs"
UNCHECKED = re.compile(r"\bcursor\s*\+\s*(?:size|length)\b|"
                       r"\b(?:size|length)\s*\+\s*cursor\b|"
                       r"\bhttp_(?:content_length|uses_chunked_transfer)\s*\(")


class FramingTests(unittest.TestCase):
    def test_wire_lengths(self):
        code = SOURCE.read_text()
        issues = sorted({code.count("\n", 0, m.start()) + 1 for m in UNCHECKED.finditer(code)})
        self.assertFalse(issues, f"adapters.rs:{issues} use checked ranges and a single framing decision")

    def test_examples(self):
        for expr in ("body[cursor..cursor + size]", "http_content_length(headers)", "length + cursor"):
            self.assertRegex(expr, UNCHECKED)
        self.assertNotRegex("cursor.checked_add(size)", UNCHECKED)
