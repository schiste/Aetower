"""Constrain per-path filesystem metadata retained by the report builders."""
from pathlib import Path
import re
import unittest

REPORTS = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports"
UNBOUNDED = re.compile(r"type TaxonomyRuleCache\s*=\s*BTreeMap|static \w+:\s*OnceLock<Mutex<(?:BTree|Hash)Map")


class MetadataCacheTests(unittest.TestCase):
    def test_taxonomy_uses_bounded_validated_slots(self):
        source = (REPORTS / "storage/cleanup.rs").read_text()
        self.assertIsNone(UNBOUNDED.search(source))
        self.assertIn("FileCache<", source)
        cache = (REPORTS / "file_cache.rs").read_text()
        for term in ("mtime_nsec()", "ctime_nsec()", "ino()", "dev()", "CAPACITY", "MAX_AGE",
                     "get_or_init(", "Arc::ptr_eq", "saturating_duration_since"):
            self.assertIn(term, cache)

    def test_rejects_unmanaged_path_maps(self):
        self.assertRegex("type TaxonomyRuleCache = BTreeMap<PathBuf, Rules>;", UNBOUNDED)
        self.assertRegex("static CACHE: OnceLock<Mutex<HashMap<String, Row>>>", UNBOUNDED)
