"""Check public boundary descriptions alongside the features they describe."""
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return " ".join((ROOT / path).read_text().split())


def gaps(text, terms):
    return [word for word in terms if word.casefold() not in text.casefold()]


class NetworkDisclosureTests(unittest.TestCase):
    def test_privacy_channels(self):
        privacy = read("PRIVACY.md")
        self.assertEqual(gaps(privacy, (
            "Sparkle", "automatic", "VirusTotal", "SHA-256", "API key", "OTLP",
            "Fleet", "Bonjour", "TCP", "without authentication or encryption",
            "host and process snapshot", "GitHub", "Cloudflare", "OAuth",
            "api.scorecard.dev", "browser", "support bundle", "MCP",
        )), [])
        self.assertNotIn("Data leaves the machine only", privacy)

    def test_security_boundaries(self):
        self.assertEqual(gaps(read("SECURITY.md"), (
            "one-time preview token", "native macOS confirmation", "administrator",
            "osascript", "Endpoint Security", "Fleet", "trusted network",
        )), [])

    def test_install_conflict(self):
        self.assertEqual(gaps(read("README.md"), (
            "/usr/local/bin/aetower", "existing", "Homebrew", "Install Command Line Tool",
        )), [])

    def test_guard_detects_missing_destination(self):
        self.assertEqual(gaps("Automatic updates", ["automatic", "VirusTotal"]), ["VirusTotal"])
