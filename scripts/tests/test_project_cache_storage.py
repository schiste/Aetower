"""Provider status is credential-scoped, project configuration is durable."""
from pathlib import Path
import re
import unittest

UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
UNSCOPED = re.compile(r"return sortedProjects\((?:record\.)?projects\)|projects: sortedProjects\(projects\)")


class ProjectCacheStorageTests(unittest.TestCase):
    def test_strip_status_at_both_sides_of_project_store(self):
        store = (UI / "RepositoryProjectModels.swift").read_text().split("enum RepositoryProjectStore {")[1]
        before_edits = store.split("static func upsert(", 1)[0]
        self.assertEqual(UNSCOPED.findall(before_edits), [])
        self.assertIn("withoutProviderStatus", before_edits)
        self.assertIn("try scrubProviderStatus", before_edits)
        self.assertLess(store.index("guard record.schemaVersion"), store.index("try scrubProviderStatus"))

    def test_raw_status_round_trip_is_blocked(self):
        self.assertRegex("return sortedProjects(record.projects)", UNSCOPED)
        self.assertRegex("projects: sortedProjects(projects)", UNSCOPED)
