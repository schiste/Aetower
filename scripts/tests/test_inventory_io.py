"""Keep verified inventory and reject late background probes after cleanup."""
from pathlib import Path
import unittest

UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def check_inventory(view, reads):
    cleanup = view.split("private func runRuntimeCleanup(", 1)[1].split("\n    }", 1)[0]
    if "postCleanupInventory" not in cleanup or "StorageRuntimeStorageService.probe()" in cleanup:
        raise AssertionError("reuse the verified cleanup inventory before fallback")
    if "inventoryReads.invalidate()" not in cleanup or "inventoryReads.read" not in view:
        raise AssertionError("route background probes through the invalidated shared read")
    if "Task.isCancelled" not in reads or "generation ==" not in reads or "inFlight" not in reads:
        raise AssertionError("guard cancelled or superseded probe results")


class InventoryIOTests(unittest.TestCase):
    def test_inventory(self):
        helper = UI / "RuntimeInventoryReads.swift"
        check_inventory((UI / "StorageView.swift").read_text(),
                        helper.read_text() if helper.exists() else "")

    def test_rejects_repeated_probe(self):
        with self.assertRaisesRegex(AssertionError, "reuse the verified"):
            check_inventory("private func runRuntimeCleanup() { await StorageRuntimeStorageService.probe() }", "")
