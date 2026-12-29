"""Storage index versions must share one canonical install."""
from collections import Counter
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage/state_store.rs"
CREATE = re.compile(r"CREATE\s+(?:UNIQUE\s+)?(?:TABLE|INDEX)\s+(?:IF\s+NOT\s+EXISTS\s+)?(\w+)", re.I)


def repeated(sql):
    return [name for name, count in Counter(name.lower() for name in CREATE.findall(sql)).items() if count > 1]


def check_ownership(store, schema):
    if CREATE.search(store) or "fn prepare_schema(" in store:
        raise AssertionError("move schema installation out of state_store.rs")
    if len(schema.splitlines()) > 950:
        raise AssertionError("review schema responsibilities before extending past 950 lines")
    if schema.count("fn prepare_schema(") != 1:
        raise AssertionError("expected one canonical prepare_schema")


class StorageSchemaTests(unittest.TestCase):
    def test_owner(self):
        for store, schema, reason in [
            ("CREATE TABLE job(x);", "fn prepare_schema()", "move schema"),
            ("", "fn prepare_schema()" + "\n" * 952, "950"),
            ("", "", "canonical"),
        ]:
            with self.subTest(reason=reason), self.assertRaisesRegex(AssertionError, reason):
                check_ownership(store, schema)

    def test_one_definition_per_object(self):
        path = SOURCE.with_suffix("") / "schema.rs"
        body = path.read_text() if path.exists() else ""
        check_ownership(SOURCE.read_text(), body)
        for name in ("storage_dirty_path", "idx_storage_measurement_job_status", "idx_storage_measurement_job_lease"):
            self.assertIn(name, CREATE.findall(body))
        self.assertFalse(duplicates := repeated(body), f"schema.rs duplicate DDL: {duplicates}")
        self.assertNotRegex(body, r"schema_version',\s*\d|SET value = \d+ WHERE key = 'schema_version'")

    def test_duplicate_after_reset(self):
        sql = "CREATE TABLE IF NOT EXISTS disk(x); DROP TABLE disk; CREATE TABLE disk(y);"
        self.assertEqual(repeated(sql), ["disk"])
        self.assertFalse(repeated("CREATE TABLE a(x); CREATE INDEX by_x ON a(x);"))
        self.assertEqual(repeated("CREATE INDEX job ON a(x); CREATE INDEX IF NOT EXISTS JOB ON a(y);"), ["job"])
