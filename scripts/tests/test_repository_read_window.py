"""Tie settled UI reports and active reads to the current repository."""
from pathlib import Path
import re
import unittest

UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


ROOT_HIT = re.compile(r"repositoryDetailReportsByRoot\s*\[\s*\w+\s*\]\s*!=\s*nil")


def method(source, name):
    return source.partition(f"func {name}(")[2].partition("\n    }")[0]


def check_bulk_eviction(state, window):
    if "repositoryReads.requestDetail(" not in method(state, "loadRepositoryStorageDetail"):
        raise AssertionError("track visible detail before serving a hit")
    request = method(window, "requestDetail")
    if not re.search(r"preferredDetail = key.*?reusable\(", request, re.S):
        raise AssertionError("prefer reused as well as newly requested details")
    finish = method(window, "finish")
    if "$0.key != preferredDetail" not in finish or "!success" not in finish:
        raise AssertionError("protect successful visible detail from bulk scorecards")


class RepositoryReadWindowTests(unittest.TestCase):
    def test_scoped_reads_and_late_result_fences(self):
        state = (UI / "AppState.swift").read_text()
        self.assertNotRegex(method(state, "loadRepositoryStorageDetail"), ROOT_HIT)
        for name in ("loadRepositoryStorageDetail", "runRepositoryScorecard"):
            self.assertIn("normalizedRepoRoot", method(state, name))
        for name in ("publishRepositoryStorageDetail", "publishRepositoryScorecardJSONResult"):
            self.assertIn("settleRepositoryRead", method(state, name))
        for name in ("upsertRepositoryProject", "removeRepositoryProject", "markStoragePathsMovedToTrash"):
            self.assertIn("invalidateRepositoryReads", method(state, name))
        self.assertIn("expireRepositoryReads()", method(state, "applySnapshotRefreshResult"))
        self.assertGreaterEqual(state.count("publishRepositoryInventoryChange("), 5)
        for tag in ("Detail", "Scorecard"):
            self.assertIn(f"repository{tag}RunIDs[key] = nil", method(state, "discardRepositoryRead"))
        self.assertIn("repositoryDetailRevision", (UI / "RepositoryView.swift").read_text())

    def test_bulk_eviction_preserves_visible_detail(self):
        state = (UI / "AppState.swift").read_text()
        window = (UI / "RepositoryReadWindow.swift").read_text()
        check_bulk_eviction(state, window)

    def test_bulk_eviction_without_preference_is_flagged(self):
        with self.assertRaisesRegex(AssertionError, "protect successful"):
            check_bulk_eviction("func loadRepositoryStorageDetail() { repositoryReads.requestDetail() }",
                                "func requestDetail() { preferredDetail = key; reusable() }\n"
                                "func finish() { settled.filter { $0.key != key } }")

    def test_unconditional_path_hits_are_flagged(self):
        self.assertRegex("if repositoryDetailReportsByRoot[key] != nil { return }",
                         ROOT_HIT)
