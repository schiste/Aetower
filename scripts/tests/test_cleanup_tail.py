"""The Storage view must not hydrate the complete append-only log."""
from pathlib import Path
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/StorageCleanupPersistence.swift"


def bounded(source):
    if any(read in source for read in ("contentsOf:", ".readToEnd(", "readDataToEndOfFile")):
        raise AssertionError("read cleanup records from a bounded tail")
    if ".seekToEnd()" not in source or ".read(upToCount:" not in source or ".close()" not in source:
        raise AssertionError("seek to the tail and close the reader")


class CleanupTailTests(unittest.TestCase):
    def test_recent_cleanup_records(self):
        bounded(SOURCE.read_text().split("func loadRecent(", 1)[1].split("private static func auditURL", 1)[0])

    def test_rejects_full_read(self):
        for line in ("String(contentsOf: url)", "Data(contentsOf: url)", "file.readToEnd()"):
            with self.assertRaisesRegex(AssertionError, "bounded tail"):
                bounded(line)
