"""Verify standalone installer flags before bundle access or signing."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]


class InstallerConfigTests(unittest.TestCase):
    def execute(self, kind, **settings):
        with tempfile.TemporaryDirectory() as root:
            return subprocess.run(
                ["sh", str(SCRIPTS / f"package-macos-{kind}.sh")],
                env={"PATH": os.environ["PATH"], "AETOWER_DIST_DIR": root, **settings},
                capture_output=True, text=True, timeout=5,
            )

    def test_validate_before_packaging(self):
        for kind, option in [("dmg", "DMG_ALLOW_UNSTYLED"), ("pkg", "ALLOW_UNSIGNED_PKG")]:
            suffix = kind.upper()
            for flag in (f"NOTARIZE_{suffix}", f"STAPLE_{suffix}", option, "NOTARIZE", "STAPLE"):
                name = "AETOWER_" + flag
                with self.subTest(kind=kind, flag=name):
                    result = self.execute(kind, **{name: "invalid-fixture"})
                    self.assertEqual(result.returncode, 2)
                    self.assertIn(name, result.stderr)
                    self.assertNotIn("invalid-fixture", result.stderr)

    def test_explicit_format_overrides_win(self):
        for kind in ("dmg", "pkg"):
            result = self.execute(kind, **{
                "AETOWER_NOTARIZE": "unused",
                "AETOWER_STAPLE": "unused",
                f"AETOWER_NOTARIZE_{kind.upper()}": "0",
                f"AETOWER_STAPLE_{kind.upper()}": "1",
            })
            self.assertEqual(result.returncode, 1)
            self.assertIn("missing app bundle", result.stderr)
