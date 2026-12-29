"""Diagnostics reads published slices and ranks only the rows it displays."""

from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def check_inputs(source):
    if re.search(r"\bstate\s*\.\s*snapshot\b", source):
        raise AssertionError("use the host and entity slices for diagnostics recommendations")
    for field in ("hostState", "entitiesState"):
        if f"state.{field}" not in source:
            raise AssertionError(f"missing published {field} input")


def check_ranking(body, limit):
    if re.search(r"\.\s*sort(?:ed)?\b", body):
        raise AssertionError(f"avoid sorting all candidates for {limit} slots")
    if not re.search(rf"OperatorRanking<[^\n]+>\(limit:\s*{limit}\)", body):
        raise AssertionError(f"retain at most {limit} candidates")


class OperatorRankingTests(unittest.TestCase):
    def test_published_inputs(self):
        check_inputs((UI / "DiagnosticsView.swift").read_text())

    def test_bounded_rankings(self):
        source = (UI / "OperatorInsights.swift").read_text()
        for name, limit in (("buildOperatorRecommendations", 5), ("topEntityNames", 3)):
            body = source.split(f"func {name}", 1)[1].split("\n}", 1)[0]
            with self.subTest(name=name):
                check_ranking(body, limit)
                self.assertNotIn("SystemSnapshot", body)

    def test_rejects_full_inputs_and_sorting(self):
        with self.assertRaisesRegex(AssertionError, "host and entity slices"):
            check_inputs("buildOperatorRecommendations(snapshot: state.snapshot)")
        for source in ("rows.sort { before($0, $1) }", "rows.sorted(by: before).prefix(3)"):
            with self.assertRaisesRegex(AssertionError, "sorting all candidates"):
                check_ranking(source, 3)
