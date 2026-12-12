from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-telemetry/src/lib.rs"
FORBIDDEN = re.compile(r"""serde_json::to_string\s*\(\s*&?\w+\.entity_kind\b""")


class TypedEntityLabelsTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: typed entity labels: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("serde_json::to_string(&entity.entity_kind)", FORBIDDEN)
