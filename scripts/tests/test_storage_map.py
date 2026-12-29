"""Disk geometry and selection belong to the map child, never the default table."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def check(host, view):
    if re.search(r"StorageCubeProjectionBuilder|storageTreemapPath|selectedTreemapNodeID|storageVisualExplorerMode|diskMap\.", host):
        raise AssertionError("map geometry and observation must stay in the map child")
    if "@State private var diskMap = StorageMapState()" not in host:
        raise AssertionError("retain map navigation across tab changes")
    if "StorageDiskMap(navigation: diskMap, roots: report.treemapRoots" not in host:
        raise AssertionError("pass only roots and view callbacks")
    if re.search(r"\b(?:AppState|SettingsStore|StorageHygieneReportModel|NSWorkspace)\b", view):
        raise AssertionError("map must be independent of application services")
    if not re.search(r"case \.table:\s*table\(\)", view) or "navigation.mode" not in view:
        raise AssertionError("build the table on demand")
    for helper in ("storageCubeGridLayout", "storageCubeRect"):
        if not re.search(rf"^private func {helper}\(", view, re.M):
            raise AssertionError("keep renderer geometry independent of the generic view")


class StorageMapTests(unittest.TestCase):
    def test_map_owner(self):
        path = UI / "StorageDiskMap.swift"
        check((UI / "StorageView.swift").read_text(), path.read_text() if path.exists() else "")

    def test_reject_ancestor_reads(self):
        for sample in ["if diskMap.mode == .table {}", "StorageCubeProjectionBuilder.build(inputs: [])"]:
            with self.assertRaisesRegex(AssertionError, "map child"):
                check(sample, "")

    def test_reject_direct_reveal(self):
        host = "@State private var diskMap = StorageMapState()\nStorageDiskMap(navigation: diskMap, roots: report.treemapRoots)"
        with self.assertRaisesRegex(AssertionError, "application services"):
            check(host, "NSWorkspace.shared.activateFileViewerSelecting(urls)")
        with self.assertRaisesRegex(AssertionError, "on demand"):
            check(host, "let table: Table")
