"""Do not replace an existing malformed client configuration with an empty one."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/LocalMcpClientRegistration.swift"
DISCARD = re.compile(r"as\?\s*\[\s*String\s*:\s*Any\s*\]\s*\?\?\s*\[\s*:\s*\]")


class McpRegistrationTests(unittest.TestCase):
    def test_preserve_existing_config(self):
        self.assertIsNone(DISCARD.search(SOURCE.read_text()), "Reject malformed client entries before writing")

    def test_invalid_encoding_is_not_empty(self):
        self.assertFalse("trimmingAsciiWhitespaceAndNewlines().isEmpty" in SOURCE.read_text())

    def test_synthetic_loss(self):
        self.assertRegex('root["mcpServers"] as? [String: Any] ?? [:]', DISCARD)
        self.assertNotRegex("guard let server = value as? [String: Any] else { throw error }", DISCARD)
