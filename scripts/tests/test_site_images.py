"""Exercise the actual site image encoder outside the fast static budget gate."""
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(shutil.which("sips") or shutil.which("magick"), "requires sips or ImageMagick 7")
class SiteImageTests(unittest.TestCase):
    def test_offline_deployment(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            curl = root / "curl"
            curl.write_text("#!/bin/sh\nexit 1\n")
            curl.chmod(0o755)
            output = root / "output"
            preview = ROOT / "assets/brand/aetower-app-icon-preview.png"
            subprocess.run(
                ["sh", str(ROOT / "scripts/prepare-cloudflare-site.sh")],
                check=True,
                env=dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", PYTHON_BIN=sys.executable,
                         AETOWER_CLOUDFLARE_SITE_DIR=str(output), AETOWER_SITE_ICON_PREVIEW=str(preview)),
            )
            assets = output / "assets"
            self.assertEqual((assets / preview.name).read_bytes(), preview.read_bytes())
            icon = (assets / "aetower-icon-96.png").read_bytes()
            self.assertEqual(struct.unpack(">II", icon[16:24]), (96, 96))
            self.assertLessEqual(len(icon), 64 * 1024)
            home = (output / "index.html").read_text()
            for name in ("monitor", "agents", "activity", "storage", "repos"):
                original = f"aetower-{name}.png"
                small = f"aetower-{name}-800.png"
                source = (ROOT / "site/assets" / original).read_bytes()
                self.assertEqual((assets / original).read_bytes(), source)
                thumbnail = (assets / small).read_bytes()
                height = struct.unpack(">I", source[20:24])[0]
                self.assertEqual(struct.unpack(">II", thumbnail[16:24]), (800, height // 2))
                self.assertLess(len(thumbnail), len(source))
                self.assertIn(f'srcset="/assets/{small} 800w, /assets/{original} 1600w"', home)
