"""Scans must acknowledge only work observed before the walk."""
from pathlib import Path
import re
import unittest


STORAGE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage"
GUARD = re.compile(r"\bchange_revision\s*<=\s*\?\d+")


def unguarded(sql):
    for update in re.finditer(r'UPDATE storage_(?:dirty_path|unknown_gap)\s+SET [^"]+', sql):
        if not GUARD.search(update[0]):
            yield update.start()


class DirtyRevisionChecks(unittest.TestCase):
    def test_scan_settlement(self):
        source = (STORAGE / "state_store.rs").read_text()
        start = source.index("fn mark_dirty_paths_clean_checked(")
        end = source.index("fn coalesced_dirty_queue_path(", start)
        errors = [source.count("\n", 0, start + pos) + 1 for pos in unguarded(source[start:end])]
        self.assertFalse(errors, f"state_store.rs:{errors} missing pre-walk dirty revision")
        self.assertFalse("self.mark_dirty_path_clean(" in source, "A size observation cannot clean a subtree")

    def test_capture_before_traversal(self):
        for name, end in [("report.rs", "let repository_cache ="),
                          ("incremental.rs", "for record in dirty_records")]:
            code = (STORAGE / name).read_text().split(end, 1)[0]
            self.assertTrue("storage_index.dirty_revision()" in code, f"{name}: capture the revision before walking")

    def test_synthetic_acknowledgement(self):
        sql = "UPDATE storage_dirty_path SET status = 'clean' WHERE path = ?1"
        self.assertEqual(list(unguarded(sql)), [0])
        self.assertFalse(list(unguarded(sql + " AND change_revision <= ?2")))
