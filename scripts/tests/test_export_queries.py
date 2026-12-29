"""Export sections share successful history reads within one request."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/export.rs"


def check_history_queries(source):
    problems = []
    for query in ("history_range_summary", "load_history_page", "load_ai_runtime_history"):
        calls = [1 + source.count("\n", 0, m.start())
                 for m in re.finditer(rf"\b{query}\s*\(", source)]
        if len(calls) != 1:
            problems.append(f"expected one {query} call site, found {calls}")
    if not re.search(r"None\s*=>\s*load_ai_runtime_history\s*\(", source):
        problems.append("AI report must only load a page when history did not supply it")
    if problems:
        raise AssertionError("export.rs: " + ", ".join(problems))


class ExportQueryTests(unittest.TestCase):
    def test_request_scoped_history(self):
        check_history_queries(SOURCE.read_text())

    def test_rejects_repeated_or_unconditional_reads(self):
        source = "db.history_range_summary(); db.load_history_page(); None => load_ai_runtime_history()"
        check_history_queries(source)
        with self.assertRaisesRegex(AssertionError, "history_range_summary"):
            check_history_queries(source + "\ndb.history_range_summary()")
        with self.assertRaisesRegex(AssertionError, "AI report"):
            check_history_queries(source.replace("None => ", ""))
