"""Protect existing Trash records and surface failed cleanup bookkeeping."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
UNSAFE_TRACKING = re.compile(
    r"\btry\?\s*(?:Data\(|JSON(?:En|De)coder\(|\w+\.write\()"
    r"|Dictionary\s*\(\s*uniqueKeysWithValues:|\bsaveItems\(\[:\]\)"
)
UNSAFE_APPEND = re.compile(r"try\?\s*FileHandle\(|\.atomic\b")


class CleanupPersistenceTests(unittest.TestCase):
    def test_existing_records_are_protected(self):
        source = (UI / "StorageCleanupPersistence.swift").read_text()
        append = source.split("static func append(", 1)[1].split("static func loadRecent(", 1)[0]
        tracking = source.split("private struct StorageTrackedTrashItem", 1)[1]
        for region, forbidden in ((append, UNSAFE_APPEND), (tracking, UNSAFE_TRACKING)):
            for match in forbidden.finditer(region):
                line = source.count("\n", 0, source.index(region) + match.start()) + 1
                with self.subTest(line=line):
                    self.fail(f"StorageCleanupPersistence.swift:{line}: preserve prior records on failure")

    def test_cleanup_view_reports_failures(self):
        view = (UI / "StorageView.swift").read_text()
        self.assertTrue("if !auditPersisted" in view, "Handle failed audit appends in StorageView")
        for warning in ("trashTrackingFailure.message", "cleanupAuditWarning"):
            self.assertTrue(f"warningBanner({warning})" in view, f"Show {warning} in StorageView")
        self.assertFalse("StorageTrackedTrashStore.clear()" in view, "Reconcile only missing entries")
        self.assertFalse("try? trackedTrash." in view, "Report failed Trash tracking")

    def test_synthetic_regressions(self):
        for sample in ("let data = try? Data(contentsOf: url)", "try? data.write(to: url)",
                       "Dictionary(uniqueKeysWithValues: records)", "saveItems([:])"):
            self.assertRegex(sample, UNSAFE_TRACKING)
        for sample in ("let file = try? FileHandle(forWritingTo: url)", "options: [.atomic]"):
            self.assertRegex(sample, UNSAFE_APPEND)
        self.assertNotRegex("try data.write(to: url, options: [.atomic])", UNSAFE_TRACKING)
