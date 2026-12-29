"""Guard the places which put OTLP configuration in diagnostic events."""

import re
import unittest
from pathlib import Path

CRATES = Path(__file__).resolve().parents[2] / "rust/crates"
UNSAFE = re.compile(
    r'\.field\(\s*"endpoint"\s*,\s*(?!&?"<redacted>")\S'
    r'|format!\(\s*"telemetry request: \{(?:err|error)\}'
)


class DiagnosticsPrivacyTests(unittest.TestCase):
    def test_raw_endpoint_and_errors(self):
        for sample in ['.field("endpoint", &self.config.endpoint)',
                       'format!("telemetry request: {error}")']:
            self.assertRegex(sample, UNSAFE)
        self.assertNotRegex('.field("endpoint", "<redacted>")', UNSAFE)

    def test_otlp_diagnostics(self):
        engine = CRATES / "aetower-core/src/engine.rs"
        for file in (engine, *engine.with_suffix("").rglob("*.rs"), CRATES / "aetower-telemetry/src/lib.rs"):
            code = file.read_text().split("#[cfg(test)]\nmod tests")[0]
            lines = [1 + code.count("\n", 0, m.start()) for m in UNSAFE.finditer(code)]
            self.assertFalse(lines, f"{file}:{lines} exposes OTLP configuration")
