from contextlib import closing
from pathlib import Path
import re
import sqlite3
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-persistence/src/lib.rs"


class MaintenanceQueryTests(unittest.TestCase):
    def test_constant_metadata_queries(self):
        block = SOURCE.read_text().split("fn maintain_with_policy_inner(", 1)[1]
        block = block.split("let mut pruned_rows", 1)[0]
        self.assertEqual(block.count(".query_row("), 1)
        sql = re.search(r'\.query_row\(\s*"([^"]+)"', block).group(1)
        for size in (0, 1, 1000):
            with self.subTest(size=size), closing(sqlite3.connect(":memory:")) as db:
                db.executescript("""
                    CREATE TABLE snapshots(captured_at_millis INTEGER);
                    CREATE TABLE snapshot_quarantine(id INTEGER);
                    INSERT INTO snapshot_quarantine VALUES(1), (2);
                """)
                db.executemany("INSERT INTO snapshots VALUES (?)", ((i,) for i in range(size)))
                calls = []
                db.set_trace_callback(calls.append)
                self.assertEqual(db.execute(sql).fetchone(), (2, size, size - 1 if size else None))
                self.assertEqual(len(calls), 1)
