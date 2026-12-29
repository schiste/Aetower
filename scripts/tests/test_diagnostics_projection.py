"""Keep diagnostic result allocations proportional to actual records."""

from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-diagnostics/src/lib.rs"


def check_projection(source):
    def body(signature):
        start = source.index(signature)
        return re.sub(r"\s+", "", source[start:source.index("\n    }", start)])

    tail = body("fn read_recent(")
    if re.search(r"(?:with_capacity|reserve(?:_exact)?)\([^;]*limit", tail):
        raise AssertionError("read_recent must not allocate from the caller's limit")
    query = body("fn query(")
    if ("events:VecDeque<Arc<DiagnosticsEvent>>" not in re.sub(r"\s+", "", source)
            or ".take(limit).cloned()" not in query
            or ".cloned()" in query.partition(".take(limit)")[0]):
        raise AssertionError("share ring events and clone only the selected results")


class DiagnosticsProjectionTests(unittest.TestCase):
    def test_query(self):
        check_projection(SOURCE.read_text())

    def test_rejects_limit_reservation(self):
        with self.assertRaisesRegex(AssertionError, "caller"):
            check_projection("fn read_recent() { VecDeque::with_capacity(limit.max(1))\n    }")

    def test_rejects_payload_clones_before_selection(self):
        source = """events: VecDeque<Arc<DiagnosticsEvent>>,
    fn read_recent() {
    }
    fn query() {
        rows.iter().cloned().take(limit).collect()
    }"""
        with self.assertRaisesRegex(AssertionError, "selected results"):
            check_projection(source)
