from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-diagnostics/src/lib.rs"
FORBIDDEN = re.compile(r"""(?m)^\s*thread::spawn\(|command_tx:\s*mpsc::Sender<|(?s:\A(?!.*impl Drop for PersistedDiagnostics.*worker\.join\(\)))""")


class DiagnosticsWorkerTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: diagnostics worker: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("thread::spawn(move || {});", FORBIDDEN)
