"""Reputation requests must be revocable and joined on engine shutdown."""
from pathlib import Path
import re
import unittest


CORE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src"
DETACHED = re.compile(r"(?m)^\s*(?:let\s+_\s*=\s*)?(?:std::)?thread::spawn\s*\(")


class ReputationLifecycleTests(unittest.TestCase):
    def test_worker_owner(self):
        source = (CORE / "adapters.rs").read_text()
        self.assertIsNone(DETACHED.search(source), "detached reputation lookup in adapters.rs")
        worker = (CORE / "adapters/reputation.rs").read_text().split("#[cfg(test)]")[0]
        self.assertIsNone(DETACHED.search(worker), "detached lookup in reputation.rs")
        self.assertIn("JoinHandle<", worker)
        self.assertIn(".join()", worker)
        self.assertIn("Arc::downgrade(", worker)

    def test_engine_shutdown(self):
        engine = (CORE / "engine.rs").read_text()
        stop = engine.split("pub fn stop(&mut self) {", 1)[1].split("\n    }", 1)[0]
        self.assertTrue("self.adapters.stop_reputation_lookups()" in stop, "engine must stop lookups")

    def test_rejects_detached_lookup(self):
        self.assertRegex("std::thread::spawn(move || lookup());", DETACHED)
        self.assertRegex("let _ = thread::spawn(move || lookup());", DETACHED)
        self.assertNotRegex("let task = thread::spawn(move || lookup());", DETACHED)
