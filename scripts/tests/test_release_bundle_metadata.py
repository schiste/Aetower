"""Check installer metadata before any signing, staging or archive access."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
HELPER = "release-bundle-metadata.sh"
BOUNDARIES = {
    "package-macos-pkg.sh": 'mkdir -p "$(dirname "$PKG_PATH")"',
    "package-macos-dmg.sh": 'WORK_DIR="$(mktemp',
    "generate-homebrew-cask.sh": 'case "$DOWNLOAD_PREFIX" in',
}
VERSION = "CFBundleShortVersionString"
BUILD = "CFBundleVersion"
IDENTIFIER = "CFBundleIdentifier"


def shared_reader(source):
    return (
        "PlistBuddy" not in source
        and f'. "$ROOT/scripts/{HELPER}"' in source
        and source.count('read_release_bundle_metadata "$APP_DIR"') == 1
    )


class BundleMetadataTests(unittest.TestCase):
    def test_consumers_use_one_reader(self):
        for name in BOUNDARIES:
            with self.subTest(script=name):
                self.assertTrue(shared_reader((SCRIPTS / name).read_text()), name)

    def test_synthetic_inline_reader(self):
        source = 'VERSION="$(/usr/libexec/PlistBuddy -c \'Print :CFBundleShortVersionString\' "$PLIST")"'
        self.assertFalse(shared_reader(source))


class OfflineBundleTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="release metadata ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.scripts = self.root / "scripts"
        self.scripts.mkdir()
        self.log = self.root / "reads"
        self.dist = self.root / "custom distribution"
        self.override = self.root / "renamed app.app"
        self.env = {
            "PATH": str(self.scripts),
            "READS": str(self.log),
            "AETOWER_DIST_DIR": str(self.dist),
            "AETOWER_INSTALLER_SIGN_IDENTITY": "fixture",
            "AETOWER_NOTARIZE": "invalid",
            "AETOWER_NOTARIZE_DMG": "0",
            "AETOWER_NOTARIZE_PKG": "0",
            "AETOWER_VERSION": "not-from-env",
            "AETOWER_BUILD_NUMBER": "not-from-env",
        }
        # The real release tools and staging commands are absent from PATH.
        (self.scripts / "dirname").symlink_to(shutil.which("dirname"))
        (self.scripts / "python3").symlink_to(sys.executable)
        shutil.copyfile(SCRIPTS / "check-release-config.py", self.scripts / "check-release-config.py")
        fake = self.scripts / "fixture-plist"
        fake.write_text("""#!/bin/sh
set -eu
[ "$#" = 3 ] && [ "$1" = -c ] && [ -f "$3" ] || exit 2
key="${2#Print :}"
printf '%s|%s\\n' "$key" "$3" >> "$READS"
if [ "$key" = "${EMPTY:-}" ]; then printf '  \\n'; exit 0; fi
if [ "$key" = "${MISSING:-}" ]; then exit 1; fi
case "$key" in
    CFBundleShortVersionString) echo "${PLIST_VERSION:-1.2.3}" ;;
    CFBundleVersion) echo "${PLIST_BUILD:-0042}" ;;
    CFBundleIdentifier) echo org.example.fixture ;;
    *) exit 2 ;;
esac
""")
        fake.chmod(0o755)
        helper = SCRIPTS / HELPER
        (self.scripts / HELPER).write_text(helper.read_text().replace("/usr/libexec/PlistBuddy", "fixture-plist"))

    def read(self, script, **env):
        self.log.write_text("")
        prefix, boundary, _ = (SCRIPTS / script).read_text().partition(BOUNDARIES[script])
        self.assertTrue(boundary, "fixture must stop before packaging")
        prefix = prefix.replace("/usr/libexec/PlistBuddy", "fixture-plist")
        path = self.scripts / script
        path.write_text(prefix + 'printf "%s|%s|%s\\n" "$VERSION" "$BUILD_NUMBER" "${BUNDLE_ID:-}"\n')
        return subprocess.run(
            ["/bin/sh", path], env={**self.env, **env}, capture_output=True, text=True, timeout=5
        )

    def test_read_bundle_versions_once_with_path_and_format_overrides(self):
        for app, env in [(self.override, {"AETOWER_APP_DIR": str(self.override)}),
                         (self.dist / "Aetower.app", {})]:
            plist = app / "Contents" / "Info.plist"
            plist.parent.mkdir(parents=True)
            plist.touch()
            for script in BOUNDARIES:
                with self.subTest(script=script, app=app):
                    result = self.read(script, **env)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    pkg = script == "package-macos-pkg.sh"
                    fields = [VERSION, BUILD] + ([IDENTIFIER] if pkg else [])
                    self.assertEqual(self.log.read_text().splitlines(), [f"{key}|{plist}" for key in fields])
                    self.assertEqual(result.stdout.strip(), "1.2.3|0042|" + ("org.example.fixture" if pkg else ""))

    def test_missing_app_plist_and_required_values_stop_the_consumer(self):
        self.env["AETOWER_APP_DIR"] = str(self.override)
        for script in BOUNDARIES:
            missing = self.read(script)
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn("missing app bundle", missing.stderr)
        plist = self.override / "Contents" / "Info.plist"
        plist.parent.mkdir(parents=True)
        for script in BOUNDARIES:
            missing = self.read(script)
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn("Info.plist", missing.stderr)
        plist.touch()
        for script in BOUNDARIES:
            for setting, key in [("MISSING", VERSION), ("EMPTY", BUILD)]:
                with self.subTest(script=script, field=key):
                    result = self.read(script, **{setting: key})
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(key, result.stderr)
                    self.assertEqual(result.stdout, "")
        result = self.read("package-macos-pkg.sh", EMPTY=IDENTIFIER)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(IDENTIFIER, result.stderr)

    def test_archive_components_match_release_preflight(self):
        plist = self.override / "Contents" / "Info.plist"
        plist.parent.mkdir(parents=True)
        plist.touch()
        self.env["AETOWER_APP_DIR"] = str(self.override)
        script = "generate-homebrew-cask.sh"
        valid = self.read(script, PLIST_VERSION="1.2_rc-1", PLIST_BUILD="1.02.3")
        self.assertEqual(valid.returncode, 0, valid.stderr)
        self.assertEqual(valid.stdout.strip(), "1.2_rc-1|1.02.3|")
        for field, malformed in [("PLIST_VERSION", "../beta"), ("PLIST_VERSION", "-rc"),
                                 ("PLIST_BUILD", ".12"), ("PLIST_BUILD", "12..3"),
                                 ("PLIST_BUILD", "12."), ("PLIST_BUILD", "a7")]:
            with self.subTest(field=field, value=malformed):
                result = self.read(script, **{field: malformed})
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertIn("invalid CFBundle", result.stderr)
