"""Prevent tick reservations from racing live capability publications."""
from pathlib import Path
import re
import unittest


ENGINE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src/engine.rs"


def check(source):
    if re.search(r"\bguard\.(?:sequence|latest_snapshot)\s*[\+\-]?=(?!=)", source):
        raise AssertionError("tick must publish sequence and snapshot together")
    body = re.search(r"fn publish_collected\(.*?\n    }", source, re.S)
    if not body or not all(field in body[0] for field in (
        "self.sequence.saturating_add(1)", "self.capabilities.values()", "self.latest_snapshot",
    )):
        raise AssertionError("publication must use live capabilities and a fresh sequence")
    if len(re.findall(r"\.publish_collected\(", source)) != 1:
        raise AssertionError("use one collected-snapshot publication site")


class SnapshotPublication(unittest.TestCase):
    def test_tick(self):
        sources = [ENGINE, *ENGINE.with_suffix("").glob("*.rs")]
        check("\n".join(p.read_text().split("#[cfg(test)]\nmod tests", 1)[0] for p in sources))

    def test_reject_early_reservation(self):
        for source in ("guard.sequence += 1;", "guard.latest_snapshot = stale;"):
            with self.subTest(source=source), self.assertRaisesRegex(AssertionError, "together"):
                check(source)

    def test_reject_stale_capabilities(self):
        with self.assertRaisesRegex(AssertionError, "live capabilities"):
            check("fn publish_collected() {\n    snapshot.capabilities = old;\n    }")
