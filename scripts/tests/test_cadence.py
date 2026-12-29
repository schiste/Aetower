"""Catch repeated floors outside the collection and export config constructors."""
from pathlib import Path
import re
import unittest


CORE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src"
CLAMP = re.compile(r"(?:active_tick_millis|gpu_sample_interval_millis|export_interval_secs|"
                   r"MCP_HELPER_LIFECYCLE_AGE_BUCKET_MILLIS)\s*\.max\(")
REDUNDANT = re.compile(r"(?:==|!=)\s*(?:true|false)\b")


def duplicate_floors(text):
    seen = set()
    for match in CLAMP.finditer(text):
        field = match[0].split(".")[0].strip()
        if field in seen or field in {"export_interval_secs", "MCP_HELPER_LIFECYCLE_AGE_BUCKET_MILLIS"}:
            yield text.count("\n", 0, match.start()) + 1
        seen.add(field)


class CadenceTests(unittest.TestCase):
    def test_decisions_are_not_repeated(self):
        for name, sources in (
            ("engine", [CORE / "engine.rs", *sorted((CORE / "engine").rglob("*.rs"))]),
            ("config", [CORE / "config.rs"]),
        ):
            code = "\n".join(source.read_text() for source in sources)
            self.assertEqual(list(duplicate_floors(code)), [], f"{name}: consume the normalized policy")
            self.assertFalse(REDUNDANT.search(code), f"{name}: compare using the boolean directly")

    def test_duplicate_controls(self):
        self.assertEqual(list(duplicate_floors("s.active_tick_millis.max(500)\ns.active_tick_millis.max(500)")), [2])
        self.assertEqual(list(duplicate_floors("exporter.config().export_interval_secs.max(5)")), [1])
        self.assertRegex("enabled == false", REDUNDANT)
