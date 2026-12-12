from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src/adapters.rs"
FORBIDDEN = re.compile(r"""version_cache:\s*(?:HashMap|BTreeMap)|\bnewly_versioned\b""")


class BoundedVersionsTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: bounded versions: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("version_cache: HashMap<String, Option<String>>,", FORBIDDEN)
