import re
from pathlib import Path
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


class UILayerTests(unittest.TestCase):
    def test_design_system(self):
        for path in (UI / "DesignSystem").rglob("*.swift"):
            with self.subTest(path=path):
                self.assertFalse(re.search(r'(?m)^\s*import (?!SwiftUI\b|Foundation\b|AppKit\b)|\b(?:AppState|FleetService|agentColor|agentLabel|URLSession|FileManager)\b', path.read_text()))

    def test_views_delegate_io(self):
        for path in UI.rglob("*View.swift"):
            with self.subTest(path=path):
                self.assertFalse(re.search(r'\b(?:JSONDecoder|URLSession)\b', path.read_text()))
