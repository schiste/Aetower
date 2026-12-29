"""Co-occurrence suggestions reuse one graph scan between sampling ticks."""

from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-history/src/lib.rs"


def method(source, name):
    return source.split(f"fn {name}(", 1)[1].split("\n    }", 1)[0]


def check_tick(body):
    if "self.refresh_grouping_cache(" not in body or re.search(
        r"self\.(?:grouping_suggestions\w*\(|cooccurrence\.iter\()", body
    ):
        raise AssertionError("reuse suggestions between co-occurrence samples")


def check_invalidation(body, mutation):
    clear = body.find("self.grouping_cache.clear()")
    if clear < 0 or clear > body.find(mutation):
        raise AssertionError(f"invalidate grouping cache before {mutation}")


class GroupingCacheTests(unittest.TestCase):
    def test_tick_uses_one_guarded_scan(self):
        source = SOURCE.read_text()
        check_tick(method(source, "update"))
        refresh = method(source, "refresh_grouping_cache")
        before, scan, _ = refresh.partition("self.grouping_suggestions_for_names(")
        self.assertTrue(scan)
        self.assertIn("self.grouping_cache.len() == names.len()", before)
        self.assertIn("display_name", before)
        self.assertIn("return;", before)

    def test_invalidate_at_mutations(self):
        source = SOURCE.read_text()
        for name, mutation in [
            ("update", "self.cooccurrence.entry("),
            ("intern_entity_id", "self.entity_index.insert("),
            ("compact_cooccurrence_window", "self.cooccurrence.values_mut()"),
        ]:
            with self.subTest(method=name):
                check_invalidation(method(source, name), mutation)

    def test_rejects_repeated_scan_and_stale_cache(self):
        with self.assertRaisesRegex(AssertionError, "reuse suggestions"):
            check_tick("self.refresh_grouping_cache(names); self.grouping_suggestions(entities);")
        with self.assertRaisesRegex(AssertionError, "invalidate grouping cache"):
            check_invalidation("pairs.insert(key); self.grouping_cache.clear();", "pairs.insert(")
