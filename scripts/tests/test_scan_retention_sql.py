"""Expired scan records are pruned on the checkpoint write, never on a read."""
from pathlib import Path
import re
import unittest

STORE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage/state_store.rs"
IGNORED = re.compile(r"let _\s*=\s*connection\.(?:execute|busy_timeout)|\.ok\(\)")


class RetentionWriteTests(unittest.TestCase):
    def test_expiry_failure_propagates(self):
        store = STORE.read_text().split("impl StorageScanStateStore {", 1)[1].split("#[cfg(test)]", 1)[0]
        self.assertEqual(IGNORED.findall(store), [])
        write, read = store.split("pub(super) fn load_resume_candidate", 1)
        self.assertRegex(write, r"(?s)\.transaction\(\).*INSERT INTO storage_scan_job_state.*"
                                r"DELETE FROM storage_scan_job_state.*\.commit\(\)")
        self.assertNotRegex(read, r"prune_old|\.execute\(")
        self.assertIn("updated_at_millis >= ?2", read)
        self.assertIn(".optional()", read)

    def test_flags_swallowed_prune_failure(self):
        self.assertRegex("let _ = connection.execute(SQL, []);", IGNORED)
        self.assertRegex("statement.query_row([], parse).ok()", IGNORED)
