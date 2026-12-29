"""Prevent partial deletes, erased SQLite causes and queue accounting races."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-persistence/src"


def violations(owner, mutations):
    if re.search(r"\b(?:keep|cutoff_millis)\s+as\s+i64", owner + mutations):
        yield "check SQLite retention parameters"
    if re.search(r"(?:pending_for_thread|pending_writes)\.store\(", owner):
        yield "only a queued Store may debit its pending slot"
    commands = owner.partition("enum HistoryCommand {")[2].partition("\n}")[0]
    if "MutationError" not in commands or "String" in commands:
        yield "keep typed errors in the writer reply"
    if re.search(r"fn mutate\([^\n]*Result<[^\n]*String", owner):
        yield "keep typed errors until the store boundary"
    if "rusqlite::Error" not in mutations or "fn source(" not in mutations:
        yield "retain the underlying SQLite error"
    if "DELETE FROM" in owner.partition("impl HistoryWriter {")[2].partition("\n}")[0]:
        yield "dispatch deletes to the mutation owner"
    if ".transaction()" not in mutations or ".commit()" not in mutations:
        yield "use an explicit transaction for multi-table mutations"


class HistoryMutationTests(unittest.TestCase):
    def test_writer_boundaries(self):
        path = SOURCE / "mutation.rs"
        findings = list(violations((SOURCE / "lib.rs").read_text(), path.read_text() if path.exists() else ""))
        self.assertFalse(findings, findings)

    def test_rejects_counter_reset_and_unchecked_delete(self):
        broken = "impl HistoryWriter { pending_for_thread.store(0); DELETE FROM snapshots WHERE t < cutoff_millis as i64;"
        self.assertEqual(len(list(violations(broken, ""))), 6)
