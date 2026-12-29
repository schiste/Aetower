"""Verify release validation before keychain access, compilation or signing."""
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]


class ReleaseConfigTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        scripts = self.root / "scripts"
        scripts.mkdir()
        for name in ("package-macos.sh", "release-preflight.sh", "check-release-config.py"):
            shutil.copyfile(SCRIPTS / name, scripts / name)
        # Stop exactly at the build boundary, including on an Apple developer machine.
        (scripts / "build-settings.sh").write_text("exit 83\n")

    def execute(self, script, **settings):
        return subprocess.run(
            ["sh", str(self.root / "scripts" / script)],
            env={"PATH": os.environ["PATH"], **settings},
            capture_output=True, text=True, timeout=5,
        )

    def test_invalid_configuration_stops_before_build_and_preflight(self):
        for script, key, value in [
            ("release-preflight.sh", "AETOWER_NOTARIZE", "true"),
            ("release-preflight.sh", "AETOWER_REQUIRE_SPARKLE", "false"),
            ("release-preflight.sh", "AETOWER_APPCAST_URL", "https://fixture@example.org/feed.xml"),
            ("package-macos.sh", "AETOWER_STAPLE", "yes"),
            ("package-macos.sh", "AETOWER_APPCAST_URL", "https://example.org/feed.xml?token=fixture"),
        ]:
            with self.subTest(script=script, key=key):
                result = self.execute(script, **{key: value})
                self.assertEqual(result.returncode, 2)
                self.assertIn(key, result.stderr)
                self.assertNotIn("fixture", result.stdout + result.stderr)
                self.assertEqual(result.stdout, "")

    def test_file_settings_and_explicit_overrides(self):
        (self.root / ".env.release.local").write_text(
            "AETOWER_APPCAST_URL='https://example.org/feed?api_key=fixture'\n"
            "AETOWER_NOTARIZE=1\n"
        )
        self.assertEqual(self.execute("package-macos.sh").returncode, 2)
        result = self.execute("package-macos.sh", AETOWER_NOTARIZE="0",
                              AETOWER_APPCAST_URL="https://example.org/feed?channel=beta")
        self.assertEqual(result.returncode, 83)

    def test_notarization_file_opt_in(self):
        (self.root / ".env.release.local").write_text("AETOWER_NOTARIZE=oops\n")
        # A local package ignores release-file notarization unless explicitly enabled.
        self.assertEqual(self.execute("package-macos.sh").returncode, 83)
        enabled = {"AETOWER_PACKAGE_LOAD_NOTARIZATION": "1"}
        self.assertEqual(self.execute("package-macos.sh", **enabled).returncode, 2)
        result = self.execute("package-macos.sh", **enabled, AETOWER_NOTARIZE="1")
        self.assertEqual(result.returncode, 83)

    def test_release_urls_are_required_even_with_a_base(self):
        config = runpy.run_path(str(SCRIPTS / "check-release-config.py"))
        self.assertTrue(config["public_feed"](""))
        for base in (None, "https://example.org/releases/appcast.xml"):
            with self.subTest(base=base), self.assertRaisesRegex(ValueError, "Missing release URL"):
                config["release_url"]("", relative_to=base)

    def test_optional_public_url(self):
        valid = runpy.run_path(str(SCRIPTS / "check-release-config.py"))["public_feed"]
        for url in ["", "https://example.org/feed", "https://example.org:443/@stable?lang=fr#notes"]:
            self.assertTrue(valid(url))
        for url in [
            "http://example.org/feed", "https:///feed", "https://[bad", "https://example.org:bogus",
            "https://user:fixture@example.org/feed", "https://example.org/feed?%74oken=fixture",
            "https://example.org/feed?apiKey=fixture", "https://example.org/feed?accessToken=fixture",
            "https://example.org/feed?x-amz-signature=fixture", "https://example.org/#access_token=fixture",
            "https://example.org/\nfeed",
        ]:
            self.assertFalse(valid(url))
