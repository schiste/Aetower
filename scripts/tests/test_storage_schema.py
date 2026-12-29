"""Storage index versions must share one canonical install."""
from collections import Counter
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage/state_store.rs"
CREATE = re.compile(r"CREATE\s+(?:UNIQUE\s+)?(?:TABLE|INDEX)\s+(?:IF\s+NOT\s+EXISTS\s+)?(\w+)", re.I)


def repeated(sql):
    return [name for name, count in Counter(CREATE.findall(sql)).items() if count > 1]


class StorageSchemaTests(unittest.TestCase):
    def test_one_definition_per_object(self):
        body = SOURCE.read_text().split("fn prepare_schema(", 1)[1].split("#[cfg(test)]", 1)[0]
        self.assertIn("storage_dirty_path", CREATE.findall(body))
        self.assertFalse(duplicates := repeated(body), f"state_store.rs duplicate DDL: {duplicates}")
        self.assertNotRegex(body, r"schema_version',\s*\d|SET value = \d+ WHERE key = 'schema_version'")

    def test_duplicate_after_reset(self):
        sql = "CREATE TABLE IF NOT EXISTS disk(x); DROP TABLE disk; CREATE TABLE disk(y);"
        self.assertEqual(repeated(sql), ["disk"])
        self.assertFalse(repeated("CREATE TABLE a(x); CREATE INDEX by_x ON a(x);"))
