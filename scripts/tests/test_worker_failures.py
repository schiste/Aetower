from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src/reports/storage/incremental.rs"
FORBIDDEN = re.compile(r"""let\s+_\s*=\s*(?:thread::Builder|storage_index\.finish_storage_measurement_job)|Err\(_\)\s*=>\s*thread::sleep""")


class WorkerFailuresTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: worker failures: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("let _ = storage_index.finish_storage_measurement_job();", FORBIDDEN)
