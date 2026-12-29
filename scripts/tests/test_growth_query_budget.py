"""Guard the number of SQL reads in generation publication and growth insights."""
from pathlib import Path
import re
import sqlite3
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage/state_store.rs"


def method(source, name):
    return source.split("fn " + name + "(", 1)[1].split("\n    }", 1)[0]


def check_batch(body):
    if re.search(r"\.query_row\(|\.scope_delta_since\(|\.growth_baseline_for_path\(|\.load_(?:cloud_)?daily_growth_totals\(", body):
        raise AssertionError("per-result SQLite read in a growth operation")


class GrowthQueryBudget(unittest.TestCase):
    def test_fixed_reads(self):
        source = SOURCE.read_text()
        with self.subTest(operation="publish"):
            check_batch(source.split("fn record_generation_growth_deltas(", 1)[1].split("\n}", 1)[0])
        for operation in ("load_growth_rates", "load_volume_forecasts", "load_growth_anomalies"):
            with self.subTest(operation=operation):
                check_batch(method(source, operation))
        insights = source.split("fn load_growth_insights(", 1)[1].split("fn load_since_last_scan_diff(", 1)
        self.assertEqual(insights[0].count("MAX(scan_millis)") + insights[1].split("\n    }", 1)[0].count("MAX(scan_millis)"), 1)

    def test_rejects_inner_read(self):
        with self.assertRaisesRegex(AssertionError, "per-result"):
            check_batch("for row in rows { old.query_row(params![row.path], get)?; }")

    def test_staged_read_count_and_prior_bytes(self):
        source = SOURCE.read_text()
        schema = (SOURCE.with_suffix("") / "schema.rs").read_text()
        columns = re.search(r'macro_rules! indexed_file_columns[^"]*"([^"]+)"', schema)[1]
        schema = re.sub(r'",\s*indexed_file_columns!\(\),\s*"', columns, schema)
        sql = source.split("fn record_generation_growth_deltas(", 1)[1].split('"', 2)[1]
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        for table in ("storage_scan_generation_stage_file", "storage_file_index"):
            ddl = re.search(r"CREATE TABLE IF NOT EXISTS " + table + r" \(.*?\);", schema, re.S)[0]
            db.execute(ddl)
        for count in (1, 1000):
            with self.subTest(paths=count):
                for table in ("storage_file_index", "storage_scan_generation_stage_file"):
                    db.execute("DELETE FROM " + table)
                    columns = [row[1] for row in db.execute("PRAGMA table_info(" + table + ")")]
                    stage = "generation_id" in columns
                    def row(i):
                        values = {"generation_id": 7, "path": f"/root/{i:04d}", "physical_bytes": i + (200 if stage else 100)}
                        return tuple(values.get(key, 0) for key in columns)
                    db.executemany("INSERT INTO " + table + " VALUES (" + ",".join("?" * len(columns)) + ")",
                                   (row(i) for i in range(0, count, 1 if stage else 2)))
                trace = []
                db.set_trace_callback(trace.append)
                rows = db.execute(sql, (7,)).fetchall()
                db.set_trace_callback(None)
                self.assertEqual(len(trace), 1)
                self.assertEqual(len(rows), count)
                self.assertEqual(len(rows[0]), 21)
                self.assertTrue(all(row[11] == i + 200 and row[20] == (i + 100 if i % 2 == 0 else 0)
                                    for i, row in enumerate(rows)))

    def test_scope_and_anomaly_statement_counts(self):
        source = SOURCE.read_text()
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.executescript("""
            CREATE TABLE storage_growth_rollup(repo_root, source_root, bucket_millis, total_delta_bytes);
            CREATE TABLE storage_growth_delta(bucket_millis, scan_millis, path, source_root, repo_root,
                                               kind, cleanup_tier, delta_bytes);
        """)
        def query(name, **bindings):
            text = method(source, name)
            sql = re.search(r'"(WITH [^"]+)"', text, re.S)[1]
            return sql.replace("\\\\", "\\").format(DAY_MILLIS=100, **bindings)

        rates = query("load_growth_rates", scope_column="repo_root", predicate="1",
                      STORAGE_GROWTH_RATE_SCOPE_LIMIT=20)
        anomalies = query("load_growth_anomalies", predicate="scan_millis = ? AND delta_bytes > 0",
                          STORAGE_GROWTH_ANOMALY_CANDIDATE_LIMIT=100)
        volumes = query("volume_observations", predicate="1", mounts="(0,?,?),(1,?,?)")
        for size in (1, 150):
            with self.subTest(items=size):
                db.execute("DELETE FROM storage_growth_rollup")
                db.execute("DELETE FROM storage_growth_delta")
                db.executemany("INSERT INTO storage_growth_rollup VALUES (?,?,?,?)", (
                    (f"repo{i:03}", "/a_" if i == 0 else "/ab", day, value)
                    for i in range(size) for day, value in [(0, 20), (100, 25), (200, 30)]))
                db.executemany("INSERT INTO storage_growth_delta VALUES (?,?,?,?,?,?,?,?)", (
                    (10, scan, f"/a/{i}", "root", "", "kind", "safe", value)
                    for i in range(size) for scan, value in [(8, 2), (9, 4), (10, 30), (10, 31)]))
                trace = []
                db.set_trace_callback(trace.append)
                series = db.execute(rates).fetchall()
                by_volume = db.execute(volumes, ("/", "/%", "/a_", r"/a\_/%")).fetchall()
                samples = db.execute(anomalies, (10, 0)).fetchall()
                db.set_trace_callback(None)
                self.assertEqual(len(trace), 3)
                self.assertEqual(len(series), min(20, size) * 3)
                self.assertEqual([item[-1] for item in series[:3]], [0, 0, 30])
                self.assertEqual(sum(r[-1] for r in by_volume if r[0] == 1), 75)
                self.assertEqual(len(samples), min(100, size * 2))
                self.assertTrue(all(r[-4:] == (2, 3.0, 10.0, 4) for r in samples))
