"""Apply the repository's existing design checks to the extracted storage views."""
from pathlib import Path
import runpy
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
UI = SCRIPTS.parent / "macos/Sources/AetowerUI"
warning = runpy.run_path(str(SCRIPTS / "quality-guard.py"))["design_system_warning_message"]


def drift(source):
    return [number for number, line in enumerate(source.splitlines(), 1) if warning(line)]


class StorageStyleTests(unittest.TestCase):
    def test_map_and_explorer(self):
        for name in ("StorageDiskMap", "StorageExplorerViews"):
            with self.subTest(view=name):
                self.assertEqual(drift((UI / f"{name}.swift").read_text()), [])

    def test_detects_new_literal_styles(self):
        self.assertEqual(drift(".font(.caption)\n.foregroundStyle(.secondary)\nCapsule()"), [1, 2, 3])
        self.assertEqual(drift(".font(AetowerDesign.Typography.caption)"), [])

    def test_rows_and_disclosure_sections(self):
        host = (UI / "StorageView.swift").read_text()
        for name in ("artifactRow", "storageExplorerTableRow", "rootsSection", "caveatsSection"):
            with self.subTest(row=name):
                row = host.split(f"private func {name}(", 1)[1].split("\n    }", 1)[0]
                self.assertEqual(drift(row), [])

    def test_statuses_stay_independent(self):
        host = (UI / "StorageView.swift").read_text()
        row = host.split("private func artifactRow(", 1)[1].split("\n    }", 1)[0]
        for condition, text in (("item.stale", "Stale"), ("item.cold", "Cold"),
                                ("item.sizeTruncated", "Partial size"),
                                ("!storageItemIsTrashActionable(item)", "Blocked")):
            with self.subTest(flag=text):
                badge = row.split(f"if {condition} {{", 1)[1].split("}", 1)[0]
                self.assertIn(f'AetowerStorageFlag("{text}"', badge)
                self.assertNotIn(f"else if {condition}", row)
