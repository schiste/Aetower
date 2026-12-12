from contextlib import closing
from pathlib import Path
import re
import sqlite3
import unittest


CRATES = Path(__file__).resolve().parents[2] / "rust/crates"


class ProjectionTests(unittest.TestCase):
    def test_explicit_projection(self):
        for path in CRATES.glob("*/src/**/*.rs"):
            self.assertIsNone(re.search(r"(?i)\bSELECT\s+\*", path.read_text()), str(path))

    def test_measurement_count(self):
        source = (CRATES / "aetower-mcp/src/reports/storage/state_store.rs").read_text()
        block = source.split("fn latest_measurement_job_debug(", 1)[1]
        sql = re.search(r'prepare\(\s*"([^"]+)"', block).group(1)
        with closing(sqlite3.connect(":memory:")) as db:
            db.execute("""CREATE TABLE storage_measurement_job (
                root_key, status, updated_at_millis, dirty_paths_json, measured_path_count,
                measured_file_count, partial, last_error)""")
            for value, count in [('["a","b"]', 2), ('[]', 0), ('["a",42]', 0), ('{}', 0), ('bad', 0)]:
                db.execute("DELETE FROM storage_measurement_job")
                db.execute("INSERT INTO storage_measurement_job VALUES(1,'ok',1,?,0,0,0,NULL)", (value,))
                self.assertEqual(db.execute(sql, (1,)).fetchone()[2], count)
