"""Guard report freshness and live cleanup checks before compiling Rust."""

from pathlib import Path
import re
import unittest


STORAGE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage"


def body(source, name):
    return source.partition(f"fn {name}(")[2].partition("\n}")[0]


def issues(report, cache):
    lookup = body(report, "index_report_sections")
    if "lock_or_recover(" in lookup or ".get_or_init(" not in cache:
        yield "share matching computations outside the global lock"
    if "saturating_duration_since" not in cache or "SECTIONS_TTL" not in cache:
        yield "bound the age of cold and growth aggregations"
    for field in ("path", "free_now_bytes", "available_bytes", "purgeable_bytes_estimate",
                  "important_usage_available_bytes", "opportunistic_usage_available_bytes"):
        if not re.search(rf"\bvolume\.{field}\b", cache):
            yield f"include forecast input {field}"
    compute = body(report, "compute_index_report_sections")
    if "build_storage_cold_data(" in compute or "load_cold_bands(" not in compute:
        yield "cache only raw cold rows"
    serve = body(report, "build_storage_hygiene_report_from_index")
    if not re.search(r"index_report_sections\(.*?hydrate_cold_data\(.*?annotate_cleanup_items_active_holders", serve, re.S):
        yield "refresh active holders even on cache hits"
    hydrate = body(report, "hydrate_cold_data")
    if not re.search(r"apply_cleanup_guardrails\(.*?annotate\(.*?storage_item_evidence\(.*?storage_item_next_step\(", hydrate, re.S):
        yield "derive cleanup evidence and advice after checking live blockers"


class IndexSectionTests(unittest.TestCase):
    def test_index_memo(self):
        cache = STORAGE / "report/sections.rs"
        found = list(issues((STORAGE / "report.rs").read_text(), cache.read_text() if cache.exists() else ""))
        self.assertFalse(found, "\n".join(found))

    def test_synthetic_stale_report(self):
        report = "fn compute_index_report_sections() { build_storage_cold_data() }"
        found = list(issues(report, "let key = volume.path.clone();"))
        self.assertIn("cache only raw cold rows", found)
        self.assertIn("refresh active holders even on cache hits", found)
        self.assertIn("include forecast input free_now_bytes", found)
        self.assertIn("bound the age of cold and growth aggregations", found)
