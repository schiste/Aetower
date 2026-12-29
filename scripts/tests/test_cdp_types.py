"""CDP metrics must come through a typed decoder, including Runtime.evaluate."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src"
DYNAMIC = re.compile(r'\bValue::as_\w+|:\s*(?:serde_json::)?Value\s*=|'
                     r'\.get\(\s*"(?:result|metrics|value|id)"\s*\)')


class CdpTests(unittest.TestCase):
    def test_metrics_reader(self):
        for file in ("adapters.rs", "adapters/cdp.rs"):
            path = SOURCE / file
            if path.exists():
                source = path.read_text().split("#[cfg(test)]\nmod tests")[0]
                lines = [1 + source.count("\n", 0, m.start()) for m in DYNAMIC.finditer(source)]
                self.assertFalse(lines, f"{file}:{lines} untyped metric response")

    def test_rejects_untyped_access(self):
        for sample in ['payload.get("result")', 'Value::as_u64', 'let reply: Value = parse()']:
            self.assertRegex(sample, DYNAMIC)
        self.assertNotRegex("reply.result.value", DYNAMIC)
