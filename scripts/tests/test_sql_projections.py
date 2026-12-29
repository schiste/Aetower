"""Prevent wide result sets on scalar reads and implicit SQL projections."""
from pathlib import Path
import re
import unittest


CRATES = Path(__file__).resolve().parents[2] / "rust/crates"
STORE = CRATES / "aetower-mcp/src/reports/storage/state_store.rs"
STAR = re.compile(r"\bSELECT\s+(?:(?:ALL|DISTINCT)\s+)?(?:\w+\.)?\*|,\s*\w+\.\*\s*(?=,|FROM\b)", re.I)


def check_projection(source):
    cleaned = re.sub(r"/\*.*?\*/|--[^\n]*", " ", source, flags=re.S)
    match = STAR.search(cleaned)
    if match:
        raise AssertionError(f"implicit projection at line {cleaned.count(chr(10), 0, match.start()) + 1}")


class ProjectionTests(unittest.TestCase):
    def test_explicit_columns(self):
        for file in sorted(CRATES.rglob("*.rs")):
            with self.subTest(path=file.relative_to(CRATES)):
                check_projection(file.read_text())

    def test_catches_stars_but_not_aggregates(self):
        for statement in ("SELECT * FROM logs", "select /* narrow */ DISTINCT\n e.* from events e",
                          "SELECT name, t.* FROM things t"):
            with self.assertRaisesRegex(AssertionError, "implicit"):
                check_projection(statement)
        check_projection("SELECT COUNT(*), SUM(cost * amount) FROM items")

    def test_scalar_dirty_reads(self):
        source = STORE.read_text()
        for name, required in (
            ("dirty_path_summary", ("COUNT(*)", "MIN(first_seen_millis)", "MAX(last_seen_millis)")),
            ("has_pending_measurements", ("SELECT EXISTS",)),
        ):
            with self.subTest(method=name):
                body = source.split(f"fn {name}(", 1)[1].split("\n    }", 1)[0]
                self.assertNotRegex(body, r"SELECT\s+path\b", "scalar requests must not stream paths")
                self.assertIn("exact_roots_predicate(", body)
                for projection in required:
                    self.assertIn(projection, body)
