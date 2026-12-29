"""Guard claim ownership across the two measurement worker settlement paths."""

from pathlib import Path
import re
import unittest


STORAGE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage"
STORE = (STORAGE / "state_store.rs").read_text()
WORKER = (STORAGE / "incremental.rs").read_text()
SETTLEMENT = re.compile(r"UPDATE storage_measurement_job\s+SET status = \?[^\"]+")


def fenced_update(sql):
    where = sql.partition("WHERE")[2]
    return all(re.search(pattern, where) for pattern in (
        r"job_id\s*=\s*\?", r"status\s*=\s*'running'", r"attempt_count\s*=\s*\?",
        r"lease_until_millis\s*=\s*\?", r"lease_until_millis\s*>\s*\?",
    ))


class MeasurementLeaseTests(unittest.TestCase):
    def test_claim_serializes_selection_and_update(self):
        claim = STORE.split("fn claim_next_storage_measurement_job(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("TransactionBehavior::Immediate", claim)

    def test_settlement_checks_live_attempt(self):
        updates = SETTLEMENT.findall(STORE)
        self.assertEqual(len(updates), 2)
        for update in updates:
            self.assertTrue(fenced_update(update), "unfenced job completion")

    def test_repeated_enqueue_keeps_running_and_pending_jobs(self):
        queues = re.findall(r'INSERT INTO storage_measurement_job \([^"]+ON CONFLICT\(job_id\)[^"]+', STORE)
        self.assertEqual(len(queues), 2)
        for sql in queues:
            self.assertIn("WHERE storage_measurement_job.status NOT IN ('running', 'pending', 'partial')", sql)

    def test_drain_does_not_settle_before_computing_budget(self):
        measure = WORKER.split("fn measure_dirty_storage_subtrees_once_with_policy(", 1)[1]
        self.assertNotIn(".record_incremental_measurement_job(", measure)

    def test_rejects_stale_and_expired_owners(self):
        base = "UPDATE storage_measurement_job SET status = ?2 WHERE job_id = ?1 AND status = 'running'"
        self.assertFalse(fenced_update(base))
        self.assertFalse(fenced_update(base + " AND attempt_count = ?4 AND lease_until_millis = ?5"))
