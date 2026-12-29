"""Pin shared cleanup behavior using only disposable build products."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
SETTINGS = SCRIPTS / "build-settings.sh"


class BuildCleanupTests(unittest.TestCase):
    def test_one_removal_owner(self):
        for caller in ("ci-local.sh", "package-macos.sh", "quality-package-smoke.sh"):
            body = (SCRIPTS / caller).read_text()
            with self.subTest(script=caller):
                self.assertFalse("remove_tree()" in body, caller)
                self.assertIn('. "$ROOT/scripts/build-settings.sh"', body)
                self.assertIn('remove_tree "', body)
        self.assertIn("remove_tree()", SETTINGS.read_text())

    def invoke(self, script, *args):
        return subprocess.run(
            ["sh", "-eu", "-c", '. "$1"; shift; ' + script, "test", str(SETTINGS), *args],
            env={**os.environ, "AETOWER_BUILD_JOBS": "1"}, capture_output=True,
            text=True, timeout=3,
        )

    def test_retry_limit_and_real_exit_status(self):
        with tempfile.TemporaryDirectory() as root:
            target = Path(root) / "old cache"
            target.mkdir()
            attempt = Path(root) / "attempts"
            stub = 'rm() { echo try >> "$audit_attempt_log"; return 1; }; audit_attempt_log="$2"; '
            result = self.invoke(stub + 'remove_tree "$1" 2 0', target, attempt)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("failed to remove", result.stderr)
            self.assertEqual(attempt.read_text().splitlines(), ["try", "try"])
            self.assertTrue(target.is_dir())
            clean = self.invoke('remove_tree "$1"; remove_tree "$1"', target)
            self.assertEqual(clean.returncode, 0, clean.stderr)
            self.assertFalse(target.exists())

    def test_dangling_symlinks_are_unlinked(self):
        with tempfile.TemporaryDirectory() as root:
            target = Path(root) / "archive"
            target.symlink_to(Path(root) / "missing")
            result = self.invoke('remove_tree "$1"', target)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(target.is_symlink())

    def test_unsafe_targets_are_refused_before_any_removal(self):
        # Always intercept removal. No real command is used with these inputs.
        for unsafe in ("", "/", "//", ".", "..", "tmp/../", "build/."):
            result = self.invoke('rm() { echo unsafe; exit 97; }; remove_tree "$1" 1 0', unsafe)
            self.assertNotEqual(result.returncode, 0, unsafe)
            self.assertIn("unsafe", result.stderr)
            self.assertEqual(result.stdout, "")

    def test_smoke_checks_the_products_it_just_built(self):
        with tempfile.TemporaryDirectory() as root:
            scripts = Path(root) / "scripts"
            scripts.mkdir()
            for name in ("smoke-package.sh", "quality-package-smoke.sh", "build-settings.sh"):
                (scripts / name).write_bytes((SCRIPTS / name).read_bytes())
            (scripts / "package-macos.sh").write_text(
                'printf "%s\\n" "$AETOWER_DIST_DIR" "$AETOWER_APP_DIR" "$AETOWER_ZIP_PATH" "$AETOWER_RELEASE_ARCHIVE"\nexit 76\n'
            )
            settings = dict(AETOWER_BUILD_JOBS="1", AETOWER_QUALITY_DISABLE_CACHE="1",
                            AETOWER_DIST_DIR="old", AETOWER_APP_DIR="other.app",
                            AETOWER_ZIP_PATH="wrong.zip", AETOWER_RELEASE_ARCHIVE="another.zip")
            for name in ("smoke-package.sh", "quality-package-smoke.sh"):
                run = subprocess.run(["sh", str(scripts / name)], env={**os.environ, **settings},
                                     timeout=3, text=True, capture_output=True)
                self.assertEqual(run.returncode, 76, run.stderr)
                dist = Path(root) / "dist"
                self.assertEqual(run.stdout.splitlines()[-4:], [
                    str(dist), str(dist / "Aetower.app"), str(dist / "Aetower.zip"),
                    str(dist / "Aetower.zip"),
                ])
