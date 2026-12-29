"""Dirty-path scoring must not query SQLite once per candidate."""
from contextlib import closing
from pathlib import Path
import re
import sqlite3
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage/state_store.rs"
DATABASE_CALL = re.compile(
    r"\b(?:connection|Connection|dirty_queue_domain_kind|dirty_queue_previous_physical_bytes)\b"
    r"|\.\s*(?:prepare|query\w*|execute)\s*\("
)


def check_scorer(source):
    match = re.search(r"(?ms)^    fn score_dirty_path_record\(.*?^    \}", source)
    if not match:
        raise AssertionError("missing dirty-path score function")
    lines = sorted({1 + source.count("\n", 0, m.start())
                    for m in DATABASE_CALL.finditer(source, match.start(), match.end())})
    if lines:
        raise AssertionError(f"state_store.rs:{lines} keep database reads outside per-path scoring")


class DirtyQueryBudgetTests(unittest.TestCase):
    def test_pure_scoring(self):
        check_scorer(SOURCE.read_text())

    def test_rejects_per_record_query(self):
        with self.assertRaisesRegex(AssertionError, "per-path scoring"):
            check_scorer("    fn score_dirty_path_record() {\n        db.query_row(sql, [path], read);\n    }")

    def test_byte_lookups_use_all_three_path_indexes(self):
        query = re.search(r'const DIRTY_PATH_CANDIDATES_SQL: &str =\s*"([^"]+)"', SOURCE.read_text())
        self.assertIsNotNone(query, "missing bounded candidate query")
        with closing(sqlite3.connect(":memory:")) as db:
            db.executescript("""
                CREATE TABLE storage_dirty_path(path TEXT PRIMARY KEY, source, flags,
                    first_seen_millis, last_seen_millis, event_count, deferred_at_millis, status);
                CREATE TABLE storage_directory_rollup(path TEXT PRIMARY KEY, physical_bytes);
                CREATE TABLE storage_path(path TEXT PRIMARY KEY, physical_bytes);
                CREATE TABLE storage_size_index(path TEXT PRIMARY KEY, allocated_bytes);
            """)
            plan = [row[3] for row in db.execute("EXPLAIN QUERY PLAN " + query[1], (16,))]
            self.assertEqual(sum("SEARCH " in line and "path=?" in line for line in plan), 3, plan)
            db.executescript("""
                INSERT INTO storage_dirty_path(path, status) VALUES
                    ('a', 'dirty'), ('b', 'dirty'), ('c', 'dirty'), ('d', 'dirty'), ('e', 'clean');
                INSERT INTO storage_directory_rollup VALUES ('a', 30), ('b', 10), ('c', 10);
                INSERT INTO storage_path VALUES ('a', 20), ('b', 40), ('c', 20);
                INSERT INTO storage_size_index VALUES ('a', 10), ('c', 50), ('e', 60);
            """)
            sizes = {row[0]: row[7] for row in db.execute(query[1], (16,))}
            self.assertEqual(sizes, {"a": 30, "b": 40, "c": 50, "d": 0})
