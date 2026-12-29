"""Reject ambiguous verification data without breaking stale startup previews."""

from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def issues(cache, summary, view):
    if re.search(r"uniqueKeysWithValues\s*:", cache + summary + view):
        yield "duplicate roots can trap"
    if "record.fingerprintsByRoot" not in cache or "updateValue(" not in cache:
        yield "verification must reject duplicate fingerprints"
    if not all(f"report.{rows}.lazy.map" in cache for rows in ("repositoryInventory", "repoFootprints")):
        yield "reject ambiguous report roots before display"
    if cache.count("record.schemaVersion == schemaVersion") < 2:
        yield "check the schema before strict reads and audits"
    if 'staleReasons.append("cache schema changed")' not in cache:
        yield "keep a decodable stale preview"
    if "uniquingKeysWith:" not in summary or view.count("StorageFootprintGrowth.index(") != 2:
        yield "reuse the first footprint for current and historical sizes"


class StorageCacheIntegrityTests(unittest.TestCase):
    def test_cache_integrity(self):
        cache = (UI / "StorageHygieneModels.swift").read_text()
        summary = (UI / "RepositorySummaryModel.swift").read_text().partition("func staticSummaries(")[2]
        view = (UI / "RepositoryView.swift").read_text().partition("func repositorySummaries(")[2]
        found = list(issues(cache, summary.partition("return report.repositoryInventory")[0],
                            view.partition("return RepositorySummaryBuilder.staticSummaries(")[0]))
        self.assertFalse(found, "\n".join(found))

    def test_synthetic_trapping_cache(self):
        source = "let index = Dictionary(uniqueKeysWithValues: record.repositories.map { ($0.repoRoot, $0) })"
        found = list(issues(source, "", ""))
        self.assertIn("duplicate roots can trap", found)
        self.assertIn("verification must reject duplicate fingerprints", found)
        self.assertIn("check the schema before strict reads and audits", found)
