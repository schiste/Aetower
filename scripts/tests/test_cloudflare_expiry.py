"""Reject unchecked OAuth expiry arithmetic and ignored conversion failures."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
UNSAFE = re.compile(r"capturedAtMillis\s*\+|UInt64\([^\n]*expiresIn[^\n]*\)\s*\*|try\?\s+token\.expiresAtMillis")


class CloudflareExpiryTests(unittest.TestCase):
    def test_expiry_conversion(self):
        for name in ("CloudflareOAuthPKCEClient.swift", "CloudflareOAuthConnectorView.swift"):
            with self.subTest(name=name):
                self.assertIsNone(UNSAFE.search((UI / name).read_text()), "Check expiry overflow before storing tokens")

    def test_rejects_unchecked_expiry(self):
        for source in ("capturedAtMillis + duration", "UInt64(expiresIn) * 1000", "try? token.expiresAtMillis()"):
            self.assertRegex(source, UNSAFE)
