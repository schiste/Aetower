"""A new persistence inventory must always produce fresh risk and timestamps."""
from pathlib import Path
import re
import unittest

SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/persistence.rs"
WHOLE = re.compile(r"PersistenceScanCache|cached_scan\(|static\s+\w+\s*:\s*OnceLock<Mutex<Option<String>>>")


class PersistenceCacheTests(unittest.TestCase):
    def test_only_stable_signatures_are_reused(self):
        source = SOURCE.read_text()
        self.assertIsNone(WHOLE.search(source))
        self.assertIn("FileCache<ProcessSignatureInfo>", source)
        self.assertIn('signature.classification != "unknown"', source)
        self.assertRegex(source, r"(?s)fn build_persistence_scan_with_mode.*?discover_persistence_scan\(mode\).*?"
                                 r"enrich_signatures\(&mut report\).*?summarize_items\(&report.items\)")

    def test_whole_report_negative_control(self):
        self.assertRegex("return cached_scan(mode, key)", WHOLE)
        self.assertRegex("static FULL: OnceLock<Mutex<Option<String>>>", WHOLE)
