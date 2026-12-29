from pathlib import Path
import re
import unittest


CRATES = Path(__file__).resolve().parents[2] / "rust/crates"
STORAGE = CRATES / "aetower-mcp/src/reports/storage"
FLAGS = re.compile(r"\b(?:is|has)_(?:pending|queued|running|started|processing|processed|done|complete[d]?|failed|cancel[l]?ed|paused|finished)\s*:\s*(?:AtomicBool|bool)\b")
PUBLISH = re.compile(r"\*\s*lock_or_recover\(&self\.state\)\s*=\s*state\s*;")
ACTIVE_UPSERT = re.compile(
    r"ON CONFLICT\(job_id\) DO UPDATE SET[^\"]*"
    r"WHERE storage_scan_job_state\.status IN \('queued', 'running', 'paused'\)"
)


def ordered_publication(source):
    writes = list(PUBLISH.finditer(source))
    if len(writes) != 1:
        return False
    before = source[:writes[0].start()].rsplit("fn ", 1)[-1]
    return "MutexGuard" in before and "persist(record)" in before


def atomic_reservation(source):
    writes = list(re.finditer(r"\bjobs\s*\.\s*insert\s*\(", source))
    if len(writes) != 1:
        return False
    before = source[:writes[0].start()].rsplit("fn ", 1)[-1]
    lock = before.rfind("lock_or_recover(&self.jobs)")
    return (
        lock >= 0
        and "find_active_by_signature(&jobs," in before[lock:]
        and not re.search(r"drop\(jobs\)|StorageScanStateStore|\.spawn\(", before[lock:])
    )


class ScanStateTests(unittest.TestCase):
    def test_lifecycle_flags(self):
        for path in CRATES.glob("*/src/**/*.rs"):
            for name, fields in re.findall(r"\bstruct\s+(\w+)[^;{}]*\{([^{}]*)\}", path.read_text()):
                self.assertLess(len(FLAGS.findall(fields)), 3, f"{path}:{name} needs a lifecycle enum")

    def test_worker_updates_are_centralized(self):
        jobs = (STORAGE / "jobs.rs").read_text()
        self.assertEqual(re.findall(r"state\.status\s*=(?!=)\s*([^;]+);", jobs), ["next"])
        self.assertTrue(ordered_publication(jobs), "publish once under the job writer after persistence")

    def test_terminal_rows_are_frozen(self):
        source = (STORAGE / "state_store.rs").read_text()
        upsert = source.split("INSERT INTO storage_scan_job_state (", 1)[1].split('",', 1)[0]
        self.assertTrue(ACTIVE_UPSERT.search(upsert), "late progress must not overwrite terminal rows")

    def test_worker_honors_rejected_work(self):
        worker = (STORAGE / "jobs.rs").read_text().split("fn run_storage_scan_job(", 1)[1]
        self.assertNotRegex(worker, r"(?m)^\s*job\.apply\(ScanEvent::Work\(")

    def test_scan_reservation_is_atomic(self):
        source = (STORAGE / "jobs.rs").read_text()
        self.assertTrue(atomic_reservation(source), "recheck the active signature under the insert lock")
        for unsafe in (
            "find_active_by_signature(&jobs, signature); let mut jobs = lock_or_recover(&self.jobs);",
            "let jobs = lock_or_recover(&self.jobs); find_active_by_signature(&jobs, signature); drop(jobs);",
        ):
            self.assertFalse(atomic_reservation(f"fn start() {{ {unsafe} jobs.insert(id, candidate); }}"))

    def test_rejects_early_publication_and_unconditional_updates(self):
        publish = "*lock_or_recover(&self.state) = state;"
        self.assertFalse(ordered_publication(f"fn save(writer: MutexGuard) {{ {publish} persist(record); }}"))
        self.assertFalse(ordered_publication(f"fn save() {{ persist(record); {publish} }}"))
        self.assertNotRegex("ON CONFLICT(job_id) DO UPDATE SET status = excluded.status", ACTIVE_UPSERT)
