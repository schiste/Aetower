"""Small source checks for controls whose text can vanish at compact widths."""
from pathlib import Path
import unittest

UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def check_map(source):
    for method in ("storageFullDiskBlock", "storageTreemapBlock"):
        block = source.split(f"private func {method}(", 1)[-1].split("private func ", 1)[0]
        for attribute in ("accessibilityLabel", "accessibilityValue", "accessibilityHint"):
            if f".{attribute}(" not in block:
                raise AssertionError(f"{method} needs {attribute} even when the tile hides its text")


class MonitorAccessibilityTests(unittest.TestCase):
    def test_map_buttons(self):
        source = (UI / "StorageDiskMap.swift").read_text()
        check_map(source)
        with self.assertRaisesRegex(AssertionError, "needs accessibilityLabel"):
            check_map(source.replace(".accessibilityLabel(node.label)", ""))
