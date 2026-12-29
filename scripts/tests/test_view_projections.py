"""Protect the request sizes and visibility of the affected macOS panels."""
from pathlib import Path
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


class ViewProjections(unittest.TestCase):
    def test_workflow_list(self):
        view = (UI / "RepositoryView.swift").read_text()
        self.assertIn("latestWorkflowRuns.prefix(2)", view)
        client = (UI / "RepositoryGitHubProviderClient.swift").read_text()
        runs = client.split("func fetchLatestWorkflowRuns(", 1)[1].split("\n    }", 1)[0]
        self.assertIn('name: "per_page", value: "2"', runs)
        self.assertIn('name: "exclude_pull_requests", value: "true"', runs)

    def test_vmmap_is_scoped_to_memory_panel(self):
        view = (UI / "DiagnosticsView.swift").read_text()
        appearance = view.split(".onAppear {", 1)[1].split(".onDisappear", 1)[0]
        self.assertNotIn("loadSelfMemoryAttribution", appearance)
        self.assertIn("guard isVisible, selectedSection == .memory,", view)
        self.assertIn("!state.selfMemoryAttributionIsLoading", view)
        self.assertEqual(view.count("topRegions: Self.regionLimit"), 2)
        self.assertIn("regions.prefix(Int(Self.regionLimit))", view)
