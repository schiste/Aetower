"""Compare public CLI, hardware and preview claims to the shipped surfaces."""
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]
SITE = ("site/index.html", "site/templates/shell.html")


def command_names(source):
    # Clap defaults to kebab-case for the top-level Command variants.
    commands = source.split("enum Command {", 1)[1].split("\n}", 1)[0]
    variants = re.findall(r"^    ([A-Z]\w*)\s*[,\{]", commands, re.MULTILINE)
    return {re.sub(r"(?<!^)([A-Z])", r"-\1", name).lower() for name in variants}


def feature_commands(text):
    section = text.split("Local MCP And CLI\n", 1)[1].split("\n## ", 1)[0]
    return set(re.findall(r"`([a-z][a-z-]*)`", section)) - {"aetower"}


def platform_matches(text, version):
    return (set(re.findall(r"macOS (\d+)(?:\+| or newer)", text)) == {version}
            and re.search(r"Apple silicon", text, re.I)
            and not re.search(r"\b(?:Intel|x86_64)\b", text, re.I))


def preview_labels(html):
    banner = re.search(r'class="alpha-tape">\s*<strong>(.*?)</strong>', html, re.S)
    yield banner.group(1) if banner else ""
    for label in re.findall(r'class="(?:eyebrow|cta-band)">(.*?)</(?:p|div)>', html, re.S):
        yield label


UNQUALIFIED = re.compile(r"nothing leaves|everything outbound is off", re.I)


class ShippedClaimsTests(unittest.TestCase):
    def test_feature_commands_match_clap(self):
        rust = (ROOT / "rust/crates/aetower-cli/src/main.rs").read_text()
        commands = command_names(rust)
        self.assertTrue(commands)
        self.assertEqual(feature_commands((ROOT / "docs/features.md").read_text()), commands)

    def test_release_hardware_and_os(self):
        validator = (ROOT / "scripts/validate-public-claims.py").read_text()
        self.assertIn('EXPECTED_PLATFORM = "arm64"', validator)
        package = (ROOT / "macos/Package.swift").read_text()
        version = re.search(r"\.macOS\(\.v(\d+)\)", package).group(1)
        for path in ("docs/download.md", *SITE):
            with self.subTest(path=path):
                text = (ROOT / path).read_text()
                if path.endswith(".md"):
                    text = text.split("## Requirements\n")[1].split("\n## ")[0]
                self.assertTrue(platform_matches(text, version))

    def test_preview_labels_and_caution(self):
        for path in SITE:
            html = (ROOT / path).read_text()
            labels = list(preview_labels(html))
            self.assertEqual(len(labels), 2)
            for label in labels:
                with self.subTest(path=path, label=label):
                    self.assertIn("Developer Preview", label)
            self.assertRegex(html, r"(?i)early[ -]alpha")

    def test_privacy_copy_allows_optional_sharing(self):
        for path in SITE:
            html = (ROOT / path).read_text()
            text = re.sub(r"<[^>]*>", " ", html)
            description = re.findall(r'<meta\s+[^>]*content="([^"]*)"', html)
            claim = UNQUALIFIED.search(" ".join([text, *description]))
            self.assertIsNone(claim, path)

    def test_reject_stale_claims(self):
        rust = "enum Command {\n    Top,\n    ShowHost {\n        name: String,\n    },\n}"
        self.assertEqual(command_names(rust), {"top", "show-host"})
        docs = "Local MCP And CLI\n- `aetower` supports `top`.\n## More\n`show-host`"
        self.assertNotEqual(command_names(rust), feature_commands(docs))
        self.assertFalse(platform_matches("Apple silicon or Intel, macOS 15+", "15"))
        self.assertFalse(platform_matches("Apple silicon, macOS 14+", "15"))
        self.assertFalse(platform_matches("Apple silicon, macOS 15+ and macOS 14+", "15"))
        old = '<p class="alpha-tape"><strong>Early alpha</strong></p> Developer Preview'
        self.assertNotIn("Developer Preview", next(preview_labels(old)))
        self.assertRegex("Nothing leaves your Mac.", UNQUALIFIED)
