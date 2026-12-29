"""Guard the project store from overwriting data that could not be loaded."""
from pathlib import Path
import re
import unittest

UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
DISCARDED = re.compile(r"try[?!]\s+(?:FileManager\.default\.(?:moveItem|createDirectory)|Data\(contentsOf:)")


class ProjectRecoveryTests(unittest.TestCase):
    def test_checked_io(self):
        store = (UI / "RepositoryProjectModels.swift").read_text().split("enum RepositoryProjectStore {")[1]
        self.assertRegex("try? FileManager.default.moveItem(at: url, to: backup)", DISCARDED)
        matches = [store.count("\n", 0, m.start()) + 1 for m in DISCARDED.finditer(store)]
        self.assertFalse(matches, f"Unchecked project I/O at store offsets {matches}")

    def test_failed_open_blocks_subsequent_save(self):
        state = (UI / "AppState.swift").read_text()
        self.assertIn("try RepositoryProjectStore.load()", state)
        self.assertIn("repositoryProjectStoreAvailable = false", state)
        method = state.split("func persistRepositoryProjects() {", 1)[1].split("\n    }", 1)[0]
        self.assertLess(method.index("guard repositoryProjectStoreAvailable"), method.index("RepositoryProjectStore.save("))
