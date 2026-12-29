"""Keep the long-running scan service bounded without expiring live scans."""
from pathlib import Path
import re
import unittest

STORAGE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage"


def unmanaged(source):
    return re.findall(r"jobs\s*:\s*Mutex\s*<\s*BTreeMap|handle\s*:\s*Mutex\s*<\s*Option\s*<\s*JoinHandle", source)


class ScanRetentionTests(unittest.TestCase):
    def test_terminal_jobs_are_retired(self):
        manager = (STORAGE / "jobs.rs").read_text()
        self.assertFalse(unmanaged(manager), "park only bounded terminal results")
        self.assertIn("self.retire(&job_for_thread)", manager)
        self.assertGreaterEqual(manager.count("self.retire(&job)"), 2)
        self.assertIn("self.expire_finished()", manager)
        cache = (STORAGE / "jobs/retention.rs").read_text()
        for term in ("MAX_RESULTS", "MAX_RESULT_BYTES", "STORAGE_SCAN_STATE_MAX_AGE_MILLIS",
                     "pop_front()", "active.remove("):
            self.assertIn(term, cache)

    def test_rejects_permanent_results_and_unused_handles(self):
        self.assertTrue(unmanaged("jobs: Mutex<BTreeMap<String, Arc<StorageScanJob>>>"))
        self.assertTrue(unmanaged("handle: Mutex<Option<JoinHandle<()>>>"))
