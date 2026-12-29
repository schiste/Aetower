"""Process lookups and wakeup profiling must use one observed snapshot."""

import re
import unittest
from pathlib import Path


REPORTS = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports"
LOOKUP = re.compile(r'Unknown entity_id:|\.find\(\|\w+\|\s*\w+\.entity_id\s*==\s*entity_id\)')
REFETCH = re.compile(r'\bbuild_entity_profile\s*\(')


class ProcessEntityPolicyTests(unittest.TestCase):
    def test_detects_divergent_lookup_and_second_observation(self):
        self.assertRegex(".find(|e| e.entity_id == entity_id)", LOOKUP)
        self.assertRegex("build_entity_profile(data_source, id, duration, stacks)", REFETCH)

    def test_share_entity_lookup(self):
        for name in ("sampling", "memory", "process_tree"):
            source = (REPORTS / "process" / f"{name}.rs").read_text().split("mod tests {")[0]
            lines = sorted({1 + source.count("\n", 0, m.start()) for m in LOOKUP.finditer(source)})
            with self.subTest(module=name):
                self.assertFalse(lines, f"{name}.rs:{lines} duplicates process entity lookup")
                self.assertIn("resolve_entity(", source)

    def test_wakeup_uses_one_snapshot(self):
        source = (REPORTS / "process/sampling.rs").read_text()
        start = source.index("fn build_wakeup_attribution(")
        scope = source[start:source.index("pub fn wakeup_attribution_json(", start)]
        self.assertEqual(scope.count(".latest_snapshot()"), 1)
        self.assertNotRegex(scope, REFETCH)
        self.assertIn("profile_from_entity(", scope)
