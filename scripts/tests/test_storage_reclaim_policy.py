"""Both persisted views of reclaimable storage must partition physical bytes."""

from pathlib import Path
import re
import sqlite3
import unittest


STORE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage/state_store.rs"


class StorageReclaimPolicyTests(unittest.TestCase):
    def test_one_indexed_policy(self):
        source = STORE.read_text()
        self.assertEqual(source.count("kind IN ('macos-app-bundle'"), 1)
        self.assertEqual(source.count("indexed_reclaim_totals("), 3)

    def test_each_row_has_one_bucket(self):
        match = re.search(r'const STORAGE_RECLAIM_AGGREGATE_SQL: &str = "([^"]+)"', STORE.read_text())
        self.assertIsNotNone(match, "expected a shared root-filtered SQL aggregate")
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.execute("""CREATE TABLE storage_file_index(
            source_root, kind, storage_role, safety, cleanup_tier, physical_bytes,
            logical_bytes, truncated, is_directory, last_scan_millis)""")
        for role, safety, tier, truncated, bucket in (
            ("cache", "safe", "safe", 0, 0),
            ("build-artifact", "review", "rebuildable", 0, 1),
            ("cache", "safe", "rebuildable", 1, 1),
            ("source", "risky", "risky", 0, 2),
            ("other", "unknown", "unknown", 0, 2),
            ("system-data", "safe", "safe", 0, 3),
            ("cache", "blocked", "safe", 0, 3),
        ):
            with self.subTest(role=role, safety=safety, tier=tier, truncated=truncated):
                db.execute("DELETE FROM storage_file_index")
                db.execute("INSERT INTO storage_file_index VALUES ('root','file',?,?,?,100,100,?,0,1)",
                           (role, safety, tier, truncated))
                row = db.execute(match[1], ("root",)).fetchone()
                self.assertEqual(row[4], sum(row[5:9]))
                self.assertEqual(row[5 + bucket], 100)
