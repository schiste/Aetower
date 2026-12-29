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
