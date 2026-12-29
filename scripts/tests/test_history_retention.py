"""Every snapshot count cap must reach the same cancellable writer operation."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-persistence/src/lib.rs"
PRUNE = re.compile(r"\.\s*prune_keep_latest\s*\(")
GUARD = re.compile(
    r"if\s+cancellation_requested\(\s*cancel\s*\)\s*\{\s*"
    r"report\.cancelled\s*=\s*true\s*;[^{}]*\breturn\s+Ok\([^;]*\);\s*\}"
    r"\s*let\s+\w+\s*=\s*self\s*\.\s*writer\s*$"
)


def check_snapshot_caps(source):
    source = re.sub(r"//[^\n]*", "", source)
    calls = list(PRUNE.finditer(source))
    if len(calls) != 1:
        raise AssertionError("Route all snapshot count caps through one prune_keep_latest call")
    if not GUARD.search(source[:calls[0].start()]):
        raise AssertionError("Check cancellation immediately before pruning snapshots")


class HistoryRetentionTests(unittest.TestCase):
    def test_snapshot_caps(self):
        check_snapshot_caps(SOURCE.read_text())

    def test_rejects_split_or_unprotected_caps(self):
        guard = "if cancellation_requested(cancel) { report.cancelled = true; return Ok(()); }\n"
        delete = "let deleted = self.writer.prune_keep_latest(keep)?;"
        check_snapshot_caps(guard + delete)
        for sample in (delete, guard + "read_counts()?;\n" + delete, guard + delete + guard + delete):
            with self.assertRaises(AssertionError):
                check_snapshot_caps(sample)
