"""Index historical sizes before the lazy repository cards are rendered."""

from pathlib import Path
import re
import unittest


VIEW = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/StorageView.swift"


def check_growth(source):
    source = re.sub(r"\s+", "", re.sub(r"//[^\n]*", "", source))
    if re.search(r"\.repoFootprints\.(?:first|filter|firstIndex)\b", source):
        raise AssertionError("avoid scanning historical footprints for each card")
    dashboard = source.partition("funcrepoFootprintDashboard(")[2].partition("funcstorageGrowthTimeline(")[0]
    setup, _, cards = dashboard.partition("ForEach(report.repoFootprints)")
    if setup.count("StorageFootprintGrowth.index(") != 2 or "StorageFootprintGrowth.index(" in cards:
        raise AssertionError("build both growth indexes once before the card loop")
    if cards.count("StorageByteGrowth.resolve(") != 1 or "storageGrowthDelta(" in source:
        raise AssertionError("resolve one growth delta per card")


class FootprintGrowthTests(unittest.TestCase):
    def test_dashboard(self):
        check_growth(VIEW.read_text())

    def test_rejects_repeated_history_searches(self):
        for expression in ("repoFootprints.first {", "repoFootprints .first(where:", "repoFootprints.filter {"):
            with self.assertRaisesRegex(AssertionError, "scanning historical footprints"):
                check_growth("state.previousStorageHygieneReport?." + expression)

    def test_rejects_index_or_delta_recomputation(self):
        setup = "func repoFootprintDashboard() { StorageFootprintGrowth.index(a); StorageFootprintGrowth.index(b)"
        cards = setup + "ForEach(report.repoFootprints) { StorageByteGrowth.resolve(a)"
        with self.assertRaisesRegex(AssertionError, "before the card loop"):
            check_growth(cards + "StorageFootprintGrowth.index(b)")
        with self.assertRaisesRegex(AssertionError, "one growth delta"):
            check_growth(cards + "StorageByteGrowth.resolve(b)")
