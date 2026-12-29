"""Forced refreshes must not hydrate prior rollups or inventory metadata."""

from pathlib import Path
import re
import unittest


STORAGE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage"


def method(file, name):
    source = (STORAGE / file).read_text()
    body = source.split(f"fn {name}(", 1)[1].split("\n}", 1)[0]
    return re.sub(r"//[^\n]*", "", body)


def check_conditional(body, loader):
    reads = list(re.finditer(rf"\.{loader}\s*\(", body))
    guard = re.search(
        r"if\s+force\s*\{\s*(?:None|BTreeMap::new\(\))\s*\}\s*else\s*\{([^{}]*)\}", body
    )
    if len(reads) != 1 or not guard or not guard.start(1) <= reads[0].start() < guard.end(1):
        raise AssertionError(f"skip {loader} during forced refresh")


def check_projection(body):
    if ".load_repository_inventory_cache(" in body or ".load_repository_inventory_roots(" not in body:
        raise AssertionError("request only repository roots during refresh")


class ForcedProjectionTests(unittest.TestCase):
    def test_no_prior_generation(self):
        check_conditional(method("ownership.rs", "refresh_ownership_boundaries"),
                          "load_active_ownership_generation")

    def test_no_prior_workspace_rollups(self):
        check_conditional(method("repo.rs", "repository_workspace_refresh_json"),
                          "load_repository_workspace_rollups")

    def test_refresh_reads_keys_only(self):
        for file, name in (("ownership.rs", "storage_ownership_refresh_json"),
                           ("repo.rs", "repository_workspace_refresh_json")):
            with self.subTest(file=file):
                check_projection(method(file, name))
        store = (STORAGE / "state_store.rs").read_text()
        if "fn load_repository_inventory_roots(" not in store:
            self.fail("provide a repository roots projection")
        read = store.split("fn load_repository_inventory_roots(", 1)[1].split("\n    }", 1)[0]
        self.assertRegex(read, r"SELECT\s+repo_root\s+FROM\s+storage_repository_inventory_cache\b")
        self.assertNotRegex(read, r"SELECT\s+\*|repository_fingerprint|last_seen_millis|last_scan_millis")

    def test_rejects_unconditional_and_full_reads(self):
        with self.assertRaisesRegex(AssertionError, "forced refresh"):
            check_conditional("let previous = index.load_previous(); if !force { use_previous(); }",
                              "load_previous")
        with self.assertRaisesRegex(AssertionError, "only repository roots"):
            check_projection("index.load_repository_inventory_cache(roots).into_keys()")
