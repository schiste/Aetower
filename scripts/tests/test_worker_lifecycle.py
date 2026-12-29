"""The incremental measurement thread must live only while a listener owns it."""
from pathlib import Path
import re
import unittest


MCP = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src"


def unmanaged(source):
    return re.findall(r"static\s+\w+\s*:\s*Mutex\s*<\s*Option\s*<\s*(?:thread::)?JoinHandle|thread::sleep\(STORAGE_BACKGROUND_WORKER_POLL\)", source)


class WorkerLifecycle(unittest.TestCase):
    def test_listener_owns_worker(self):
        worker = (MCP / "reports/storage/incremental.rs").read_text()
        self.assertFalse(unmanaged(worker))
        self.assertTrue(".unpark()" in worker and ".join()" in worker)
        self.assertTrue("start_storage_background_services()" not in (MCP / "lib.rs").read_text())
        self.assertRegex((MCP / "transport.rs").read_text(), r"_storage_worker\s*=\s*Some\(\s*crate::reports::storage::start_storage_background_services\(")

    def test_reject_detached_loop(self):
        self.assertTrue(unmanaged("static BG: Mutex<Option<thread::JoinHandle<()>>> = Mutex::new(None);"))
        self.assertTrue(unmanaged("thread::sleep(STORAGE_BACKGROUND_WORKER_POLL);"))
