"""Package reuse must respect changed helper scripts and signing opt-ins."""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
CACHE = "quality-package-smoke.sh"


def missing_readers(package, cache):
    readers = set(re.findall(r'^\.\s+"\$ROOT/(scripts/[\w.-]+\.sh)"', package, re.M))
    key = cache.partition("package_cache_key() {")[2].partition("\n}")[0]
    return {reader for reader in readers if reader not in key}


class SmokeInputs(unittest.TestCase):
    def test_includes_package_readers(self):
        missing = missing_readers((SCRIPTS / "package-macos.sh").read_text(), (SCRIPTS / CACHE).read_text())
        self.assertFalse(missing, missing)
        self.assertEqual(missing_readers('. "$ROOT/scripts/new.sh"', ""), {"scripts/new.sh"})

    def test_uncommitted_helper_edit_changes_key_and_notary_load_bypasses_cache(self):
        with tempfile.TemporaryDirectory(prefix="package cache ") as directory:
            root = Path(directory).resolve()
            scripts = root / "scripts"
            scripts.mkdir()
            env = {"HOME": directory, "PATH": "/usr/bin:/bin", "AETOWER_BUILD_JOBS": "1",
                   "GIT_CONFIG_NOSYSTEM": "1"}
            for file in ("release-environment.sh", "build-settings.sh"):
                shutil.copyfile(SCRIPTS / file, scripts / file)
            # Exercise only the actual cache functions. No builds or signing.
            preamble = (SCRIPTS / CACHE).read_text().partition("\nif ! cache_allowed; then")[0]
            preamble = preamble.replace("/usr/bin/swift --version", "echo fixture")
            probe = scripts / CACHE
            probe.write_text(preamble + "\nif cache_allowed; then package_cache_key || echo rebuild; else echo rebuild; fi\n")
            for args in (["init", "-q", "--template="], ["add", "scripts"],
                         ["-c", "user.name=CI", "-c", "user.email=ci@example.org", "commit", "-qm", "base"]):
                subprocess.run(["git", *args], env=env, cwd=root, check=True, timeout=5)

            def key(**extra):
                return subprocess.run(["sh", str(probe)], cwd=root, env={**env, **extra}, check=True,
                                      text=True, capture_output=True, timeout=5).stdout.strip()

            old = key()
            self.assertRegex(old, r"^[0-9a-f]{64}$")
            self.assertEqual(old, key())
            with (scripts / "release-environment.sh").open("a") as helper:
                helper.write("\n# configuration change\n")
            self.assertNotEqual(old, key())
            self.assertEqual(key(AETOWER_PACKAGE_LOAD_NOTARIZATION="1"), "rebuild")

            initial = key()
            icon = root / "outside.png"
            icon.write_bytes(b"first")
            custom = key(AETOWER_APP_ICON_SOURCE=str(icon))
            icon.write_bytes(b"second")
            with self.subTest("changed external file"):
                self.assertNotEqual(custom, key(AETOWER_APP_ICON_SOURCE=str(icon)))
            subprocess.run(["git", "tag", "v2.0"], env=env, cwd=root, check=True, timeout=5)
            with self.subTest("same HEAD with a new version"):
                self.assertNotEqual(initial, key())
            config = root / ".env.release.local"
            config.write_text('export AETOWER_APP_ICON_SOURCE=outside.png\n')
            with self.subTest("dynamic release inputs"):
                self.assertEqual(key(), "rebuild")
            config.unlink()
            (scripts / "release-environment.sh").unlink()
            with self.subTest("missing tracked input"):
                self.assertEqual(key(), "rebuild")
