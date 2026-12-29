"""Keep entity profile requests aligned with both macOS stack lists."""

from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def method(source, name):
    return source.partition(f"func {name}(")[2].partition("\n    }")[0]


def issues(state, models, views):
    profile = method(state, "runEntityProfile")
    if "topStacks: UInt32 = EntityProfileReportModel.visibleStackLimit" not in profile:
        yield "request the visible entity stack count by default"
    if "topStacks: topStacks" not in profile:
        yield "forward explicit profile limits"
    model = models.partition("struct EntityProfileReportModel:")[2].partition("\n}")[0]
    if "static let visibleStackLimit: UInt32 = 4" not in model or not re.search(
        r"var visibleStacks:.*?topStacks\.prefix\(Int\(Self\.visibleStackLimit\)\)", model, re.S
    ):
        yield "retain the first four ranked stacks"
    for name, view in views.items():
        if "ForEach(profile.visibleStacks)" not in view or "profile.threadCount" in view:
            yield f"{name} must use only displayed profile rows and the summary"


class EntityProfileBudgetTests(unittest.TestCase):
    def test_profile_request_and_both_consumers(self):
        state = (UI / "AppState.swift").read_text()
        models = (UI / "EntityAnalysisModels.swift").read_text()
        views = {name: (UI / name).read_text() for name in ("EntityDetailView.swift", "Chau7View.swift")}
        found = list(issues(state, models, views))
        self.assertFalse(found, "\n".join(found))

    def test_process_counts_and_wakeup_inputs_are_separate(self):
        state = (UI / "AppState.swift").read_text()
        for name in ("runProcessSample", "runEntityWakeupAttribution"):
            self.assertIn("topStacks: UInt32 = 6", method(state, name))
        self.assertIn("sample.threadCount", (UI / "ProcessOperatorPanel.swift").read_text())

    def test_synthetic_six_for_four(self):
        bad = "func runEntityProfile(topStacks: UInt32 = 6) { profile(topStacks: topStacks) }"
        self.assertIn("request the visible entity stack count by default", issues(bad, "", {}))
