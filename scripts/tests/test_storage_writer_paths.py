from pathlib import Path
import re
import unittest


STORAGE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage"
LOCAL_POLICY = re.compile(r"\bfn\s+(?:writer_record_path_prefixes|normalized_writer_path_prefix|paths_overlap)\s*\(")


class StorageWriterPathTests(unittest.TestCase):
    def test_consumers_share_path_rules(self):
        for name in ("attribution.rs", "cleanup.rs"):
            source = (STORAGE / name).read_text()
            self.assertIsNone(LOCAL_POLICY.search(source), f"{name} duplicates writer path rules")
            self.assertIn("writer_record_path_prefixes(record,", source)
            self.assertIn("paths_overlap(", source)

    def test_local_policy_is_rejected(self):
        self.assertRegex("fn paths_overlap(left: &str, right: &str)", LOCAL_POLICY)
