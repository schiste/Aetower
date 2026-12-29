"""Check public boundary descriptions alongside the features they describe."""
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return " ".join((ROOT / path).read_text().split())


def gaps(text, terms):
    return [word for word in terms if word.casefold() not in text.casefold()]


UNQUALIFIED = re.compile(
    r"never leaves (?:the|your) Mac|every (?:outbound )?channel.{0,50}(?:opt in|opt-in)"
    r"|not unless you opt in|nothing leaves (?:the|your) Mac",
    re.I,
)


class NetworkDisclosureTests(unittest.TestCase):
    def test_privacy_channels(self):
        privacy = read("PRIVACY.md")
        self.assertEqual(gaps(privacy, (
            "Sparkle", "automatic", "VirusTotal", "SHA-256", "API key", "OTLP",
            "Fleet", "Bonjour", "TCP", "TLS", "pairing code", "Keychain",
            "host and process snapshot", "GitHub", "Cloudflare", "OAuth",
            "api.scorecard.dev", "browser", "support bundle", "MCP",
        )), [])
        self.assertNotIn("Data leaves the machine only", privacy)

    def test_security_boundaries(self):
        self.assertEqual(gaps(read("SECURITY.md"), (
            "one-time preview token", "native macOS confirmation", "administrator",
            "osascript", "Endpoint Security", "Fleet", "trusted network", "pairing code", "forward secrecy",
        )), [])

    def test_install_conflict(self):
        self.assertEqual(gaps(read("README.md"), (
            "/usr/local/bin/aetower", "existing", "Homebrew", "Install Command Line Tool",
        )), [])

    def test_guard_detects_missing_destination(self):
        self.assertEqual(gaps("Automatic updates", ["automatic", "VirusTotal"]), ["VirusTotal"])

    def test_published_site(self):
        for name in ("site/index.html", "site/pages/ai-agent-monitoring.html",
                     "site/pages/vs-activity-monitor.html", "scripts/build-site-pages.py"):
            page = read(name)
            with self.subTest(path=name):
                self.assertIsNone(UNQUALIFIED.search(page))
                self.assertIn("Fleet", page)
                self.assertIn("Sparkle", page)
        self.assertIn("host and process snapshot", read("site/index.html"))
        faq = read("scripts/build-site-pages.py").split('"/privacy/": [', 1)[1].split('"/security/": [', 1)[0]
        self.assertIn("automatic update checks", faq)

    def test_absolute_promises(self):
        for claim in ("It never leaves the Mac.", "Every outbound channel is opt-in.",
                      "Every channel that could leave the machine is opt-in.", "Not unless you opt in."):
            self.assertRegex(claim, UNQUALIFIED)

    def test_onboarding_and_limits(self):
        for path in ("docs/download.md", "docs/known-limitations.md"):
            with self.subTest(path=path):
                page = read(path)
                self.assertNotIn("data stays local unless", page.lower())
                self.assertEqual(gaps(page, ("Fleet", "Sparkle", "PRIVACY.md")), [])

    def test_in_app_disclosures(self):
        for name in ("FleetView", "SettingsView"):
            with self.subTest(view=name):
                view = read(f"macos/Sources/AetowerUI/{name}.swift")
                self.assertEqual(gaps(view, ("host and process snapshot",
                                             "TLS", "pairing code")), [])
                self.assertNotIn("without authentication or encryption", view)
        fleet = read("macos/Sources/AetowerUI/FleetView.swift")
        for token in ("SecureField(", "FleetService.replaceKey(", ".privacySensitive()", "FleetKey.generate()"):
            self.assertIn(token, fleet)
        self.assertNotIn("UserDefaults", fleet)
        settings = read("macos/Sources/AetowerUI/SettingsView.swift")
        self.assertIn("SHA-256 hash and your API key", settings)
        self.assertNotIn("Only the file's SHA-256", settings)
