from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage/incremental.rs"
FORBIDDEN = re.compile(r"""let\s+_\s*=\s*(?:thread::Builder|storage_index\.finish_storage_measurement_job)|Err\(_\)\s*=>\s*thread::sleep""")
QUEUE_WRITES = re.compile(
    r"^(?P<indent> *)fn (?:record_filesystem_events_for_source|persist_filesystem_events|"
    r"collapse_volatile_dirty_paths|apply_dirty_queue_backpressure_with_limit|"
    r"dirty_queue_root_has_dirty_descendant|mark_unknown_gap_roots|update_event_cursor|"
    r"event_cursor)(?:_checked)?\(.*?^(?P=indent)\}",
    re.M | re.S,
)
UNCHECKED = re.compile(
    r"let\s+_\s*=\s*\w+\.(?:execute|commit)\(|let\s+Ok\([^)]*\)\s*=\s*\w+\."
    r"|\.unwrap_or\(0\)|\.ok\(\)|\.is_ok\(\)|rows\.flatten\(\)"
)


class WorkerFailuresTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: worker failures: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("let _ = storage_index.finish_storage_measurement_job();", FORBIDDEN)

    def test_dirty_queue_writes(self):
        source = SOURCE.with_name("state_store.rs").read_text()
        scopes = list(QUEUE_WRITES.finditer(source))
        self.assertGreaterEqual(len(scopes), 7)
        lines = [1 + source.count("\n", 0, match.start())
                 for scope in scopes
                 for match in UNCHECKED.finditer(source, scope.start(), scope.end())]
        self.assertFalse(lines, f"state_store.rs:{lines} unchecked queue operation")

    def test_dirty_queue_synthetic_failures(self):
        for statement in (
            "let _ = transaction.commit();", "let _ = statement.execute(params![]);",
            "upsert.execute(row).unwrap_or(0)", "query_row(sql).ok()", "rows.flatten()",
        ):
            self.assertRegex(statement, UNCHECKED)
