"""Keep untrusted device URLs and unchecked polling arithmetic out of SwiftUI."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
UNSAFE = re.compile(r"UInt64\(interval\)\s*\*|\binterval\s*\+\s*5|verificationURI:\s*response\.verificationURI|URL\(string: uri\)")


class GitHubDeviceTests(unittest.TestCase):
    def test_polling_and_navigation(self):
        for name in ("GitHubOAuthDeviceClient.swift", "GitHubOAuthConnectorView.swift"):
            with self.subTest(name=name):
                self.assertIsNone(UNSAFE.search((UI / name).read_text()), "Validate device responses before use")

    def test_rejects_unchecked_inputs(self):
        for source in ("UInt64(interval) * 1000000000", "interval + 5", "verificationURI: response.verificationURI"):
            self.assertRegex(source, UNSAFE)
