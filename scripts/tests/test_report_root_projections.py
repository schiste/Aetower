"""Root-filter index reads in SQL and use the keys-only projection on memo probes."""

from pathlib import Path
import re
import unittest


STORAGE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage"


def check_scoped(body, column):
    if (f'exact_roots_predicate(roots, "{column}")' not in body
            or not re.search(r"WHERE\s+\{predicate\}", body)
            or "path_is_under_root(" in body):
        raise AssertionError(f"filter {column} in SQL before decoding rows")


def check_probe(body):
    if ".load_repository_inventory_cache(" in body or ".load_repository_inventory_roots(" not in body:
        raise AssertionError("memo probes need repository paths only")


class ReportRootProjections(unittest.TestCase):
    def test_scoped_reads(self):
        source = (STORAGE / "state_store.rs").read_text()
        for method, column in (
            ("load_repository_inventory_cache", "repo_root"),
            ("load_repository_workspace_rollups", "root_path"),
            ("load_index_summaries", "source_root"),
        ):
            with self.subTest(method=method):
                body = source.split(f"fn {method}(", 1)[1].split("\n    }", 1)[0]
                check_scoped(body, column)

    def test_probe_reads_only_repository_keys(self):
        report = (STORAGE / "report.rs").read_text()
        check_probe(report.split("fn repository_fingerprint_memo_key(", 1)[1].split("\n}", 1)[0])

    def test_rejects_full_reads(self):
        with self.assertRaisesRegex(AssertionError, "before decoding"):
            check_scoped("SELECT root_path, sub_buckets_json FROM rollups", "root_path")
        with self.assertRaisesRegex(AssertionError, "paths only"):
            check_probe("index.load_repository_inventory_cache(roots).into_keys()")
