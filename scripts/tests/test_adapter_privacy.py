"""Screen Chromium status and MCP startup diagnostics for raw configuration."""

import re
import unittest
from pathlib import Path


CRATES = Path(__file__).resolve().parents[2] / "rust/crates"
RAW_ENDPOINT = re.compile(r'\{(?:raw|endpoint|host|path)\b|\bformat!\([^;]*,\s*raw\b')
RAW_CHROMIUM_ERROR = re.compile(
    r'\.field\(\s*"error"\s*,\s*&?error\b'
    r'|last_chromium_fetch_millis,\s*state\.chromium_last_error\.as_deref\(\)\s*,'
)
RAW_SOCKET = re.compile(r'\.field\(\s*"(?:path|error)"\s*,\s*(?!"<redacted>"\s*\))\S')


class AdapterPrivacyTests(unittest.TestCase):
    def test_synthetic_exposure(self):
        self.assertRegex('format!("configured at {raw}")', RAW_ENDPOINT)
        self.assertRegex('.field("error", error)', RAW_CHROMIUM_ERROR)
        for field in ['.field("path", path_display)', '.field("error", &error)']:
            self.assertRegex(field, RAW_SOCKET)
        self.assertNotRegex('.field("path", "<redacted>")', RAW_SOCKET)

    def test_chromium_status_and_refresh(self):
        src = (CRATES / "aetower-core/src/adapters.rs").read_text()
        for start, end, rule in [
            ("fn capability_status(", "CapabilityKind::DockerSocket =>", RAW_ENDPOINT),
            ("fn refresh_chromium_cache(", "\n}", RAW_CHROMIUM_ERROR),
            ("fn chromium_runtime_detail(", "\n}", RAW_CHROMIUM_ERROR),
        ]:
            with self.subTest(scope=start):
                offset = src.index(start)
                lines = [1 + src.count("\n", 0, m.start())
                         for m in rule.finditer(src, offset, src.index(end, offset))]
                self.assertFalse(lines, f"adapters.rs:{lines} exposes endpoint or error")

    def test_mcp_startup_diagnostics(self):
        src = (CRATES / "aetower-ffi/src/lib.rs").read_text()
        offset = src.index("fn start_local_mcp_server(")
        lines = [1 + src.count("\n", 0, m.start())
                 for m in RAW_SOCKET.finditer(src, offset, src.index("\n    }", offset))]
        self.assertFalse(lines, f"aetower-ffi/src/lib.rs:{lines} exposes a socket path")
