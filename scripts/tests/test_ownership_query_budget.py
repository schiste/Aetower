"""Limit dirty-path reads to one snapshot per ownership or workspace refresh."""

from pathlib import Path
import re
import unittest


STORAGE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage"


def check_refresh(code, item):
    body = re.sub(r"//[^\n]*", "", code)
    loop = re.search(rf"\bfor\s+{item}\s+in\b", body)
    reads = list(re.finditer(r"\.latest_dirty_millis_by_root\s*\(", body))
    if (not loop or len(reads) != 1 or reads[0].start() > loop.start()
            or re.search(r"\.latest_dirty_millis_for_(?:root|boundary)\s*\(", body)):
        raise AssertionError(f"batch dirty timestamps once before the {item} loop")
    if not re.search(r"if\s+force\s*\|\|[^{}]+\{\s*BTreeMap::new\(\)", body[:reads[0].start()]):
        raise AssertionError("forced refresh must skip dirty-path reads")


class OwnershipQueryBudgetTests(unittest.TestCase):
    def test_ownership_refresh(self):
        code = (STORAGE / "ownership.rs").read_text()
        refresh = code.split("fn storage_ownership_refresh_json(", 1)[1]
        check_refresh(refresh.split("fn repository_ownership_boundary_roots(", 1)[0], "boundary")

    def test_workspace_refresh(self):
        code = (STORAGE / "repo.rs").read_text()
        refresh = code.split("fn repository_workspace_refresh_json(", 1)[1]
        check_refresh(refresh.split("\n}", 1)[0], "root")

    def test_shared_read(self):
        code = (STORAGE / "state_store.rs").read_text()
        self.assertFalse(re.search(r"fn latest_dirty_millis_for_(?:root|boundary)\(", code),
                         "retire the per-root and per-boundary reads")
        read = code.split("fn latest_dirty_millis_by_root", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(read.count("FROM storage_dirty_path"), 1)
        self.assertEqual(read.count(".query_map("), 1)
        self.assertNotIn(" LIKE ", read)
        self.assertNotIn("rows.flatten()", read)

    def test_rejects_repeated_or_forced_reads(self):
        with self.assertRaisesRegex(AssertionError, "before the boundary loop"):
            check_refresh("for boundary in boundaries { index.latest_dirty_millis_by_root(roots); }",
                          "boundary")
        with self.assertRaisesRegex(AssertionError, "forced refresh"):
            check_refresh("index.latest_dirty_millis_by_root(roots); for root in roots {}", "root")
