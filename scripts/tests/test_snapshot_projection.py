"""Unchanged polls and export must not deep-copy a system snapshot."""
from pathlib import Path
import unittest


CRATES = Path(__file__).resolve().parents[2] / "rust/crates"


class SnapshotProjectionTests(unittest.TestCase):
    def test_idle_poll_checks_the_scalar_before_loading(self):
        source = (CRATES / "aetower-mcp/src/tools/snapshot.rs").read_text()
        miss = source.split("fn tool_current_snapshot(", 1)[1].split("None => {", 1)[1]
        self.assertLess(miss.index(".latest_sequence()"), miss.index(".wait_for_nonzero_snapshot()"))
        self.assertIn("sequence > 0 && sequence <= last_sequence", miss)

    def test_export_pins_snapshot(self):
        source = (CRATES / "aetower-ffi/src/lib.rs").read_text()
        export = source.split("fn export_snapshot_json(", 1)[1].split("\n    }", 1)[0]
        self.assertNotIn(".latest_snapshot()", export)
        self.assertIn(".latest_snapshot_arc()", export)
