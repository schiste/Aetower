from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-history/src/lib.rs"
FORBIDDEN = re.compile(r"""entities\s*\.iter_mut\(\)\s*\.find\(\|\w+\|\s*\w+\.entity_id\s*==""")


class ProcessLookupsTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: process lookups: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("entities.iter_mut().find(|value| value.entity_id == id)", FORBIDDEN)
