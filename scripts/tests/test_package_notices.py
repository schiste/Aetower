"""Verify license resources without running compilers or signing tools."""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
NAME = "THIRD-PARTY-NOTICES.md"
RESOURCE = f"Contents/Resources/{NAME}"
CONTENTS = "# Third-Party Dependency Inventory\n\n## Upstream license texts\n\nFixture license\n"


def check_order(package, release, smoke):
    generator = "generate-third-party-notices.sh"
    if generator in release or package.count(generator) != 1:
        raise AssertionError("only the package may generate notices, once")
    first_sign = re.search(r"^\s*sign_target\s+", package, re.MULTILINE)
    if not first_sign or generator not in package[:first_sign.start()]:
        raise AssertionError("notices must precede signing")
    before_signing = package[package.index(generator):first_sign.start()]
    if NAME not in package or "cmp " not in before_signing:
        raise AssertionError("verify the copy before signing")
    for script in (before_signing, smoke):
        if any(heading not in script for heading in CONTENTS.splitlines() if heading.startswith("#")):
            raise AssertionError("verify the inventory and license texts")


class NoticeGuard(unittest.TestCase):
    def test_release_scripts(self):
        scripts = ("package-macos.sh", "release.sh", "smoke-package.sh")
        check_order(*((SCRIPTS / script).read_text() for script in scripts))

    def test_rejects_late_and_duplicate_generation(self):
        call = 'sh "$ROOT/scripts/generate-third-party-notices.sh"'
        with self.assertRaisesRegex(AssertionError, "precede signing"):
            check_order('sign_target "$APP_DIR" runtime\n' + call, "", "")
        with self.assertRaisesRegex(AssertionError, "once"):
            check_order(call, call, "")


class PackageNotices(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="notice package ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.scripts = self.root / "scripts"
        self.scripts.mkdir()
        self.events = self.root / "events"
        self.env = {
            "PATH": f"{self.scripts}:/usr/bin:/bin", "HOME": str(self.root),
            "AETOWER_SIGN_IDENTITY": "-", "AETOWER_VERSION": "1.0", "AETOWER_BUILD_NUMBER": "42",
            "AETOWER_BUILD_JOBS": "1", "AETOWER_APP_ICON_PATH": str(self.root / "fixture.icns"),
            "EVENTS": str(self.events), "FIXTURE": CONTENTS,
        }
        for script in ("package-macos.sh", "smoke-package.sh"):
            text = (SCRIPTS / script).read_text().replace("/usr/bin/swift", "fixture-swift")
            (self.scripts / script).write_text(text.replace("/usr/libexec/PlistBuddy", "fixture-plist"))
        for script in ("release-environment.sh", "build-settings.sh", "check-release-config.py"):
            shutil.copyfile(SCRIPTS / script, self.scripts / script)
        for script in ("build-rust.sh", "generate-app-icon.sh", "relocate-macos-executable.py"):
            (self.scripts / script).touch()
        for file in ("LICENSE.md", "fixture.icns", "products/AetowerApp", "products/Sparkle.framework/fixture",
                     "products/AetowerMac_AetowerUI.bundle/Aethyme/agent-contracts/v1/templates/AGENTS.md",
                     "rust/target/release/libaetower_ffi.dylib", "rust/target/release/aetower-mcp",
                     "rust/target/release/aetower"):
            path = self.root / file
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("#!/bin/sh\nexit 0\n")
            path.chmod(0o755)
        self.stub("fixture-swift", 'echo "$HOME/products"')
        self.stub("fixture-plist", 'case "$2" in *IconFile) echo Aetower ;; *) echo 15.0 ;; esac')
        self.stub("strip", "exit 0")
        for tool in ("security", "xcrun"):
            self.stub(tool, "exit 96")
        self.stub("codesign", 'echo "$1" >> "$EVENTS"')
        self.stub("ditto", f'cp "$4/{RESOURCE}" "$5"')
        self.stub("cp", '''/bin/cp "$@"
if [ "${CORRUPT:-0}" = 1 ]; then
    case "$2" in */Resources/THIRD-PARTY-NOTICES.md) echo corrupted >> "$2" ;; esac
fi''')
        self.stub("generate-third-party-notices.sh", '''echo generate >> "$EVENTS"
dist="${AETOWER_DIST_DIR:-$HOME/dist}"
out="${AETOWER_THIRD_PARTY_NOTICES_PATH:-$dist/THIRD-PARTY-NOTICES.md}"
mkdir -p "$(dirname "$out")"
printf '%s' "$FIXTURE" > "$out"
exit "${GENERATOR_STATUS:-0}"''')

    def stub(self, name, body):
        path = self.scripts / name
        path.write_text(f"#!/bin/sh\nset -eu\n{body}\n")
        path.chmod(0o755)

    def invoke(self, script="package-macos.sh", *args, success=True, **extra):
        self.events.write_text("")
        result = subprocess.run(["sh", self.scripts / script, *args], env={**self.env, **extra},
                                cwd=self.root, timeout=5, capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return self.events.read_text().splitlines()

    def test_once_before_signing_with_explicit_override(self):
        dist = self.root / "custom dist"
        notices = self.root / "custom notices" / "licenses.md"
        (self.root / ".env.release.local").write_text('AETOWER_THIRD_PARTY_NOTICES_PATH="$HOME/stale"\n')
        events = self.invoke(AETOWER_DIST_DIR=str(dist), AETOWER_THIRD_PARTY_NOTICES_PATH=str(notices))
        self.assertEqual(events[:2], ["generate", "--force"])
        self.assertEqual(events.count("generate"), 1)
        self.assertFalse((self.root / "stale").exists())
        self.assertEqual(notices.read_text(), CONTENTS)
        for path in (dist / "Aetower.app" / RESOURCE, dist / "Aetower.zip"):
            self.assertEqual(path.read_bytes(), notices.read_bytes())

    def test_generation_or_copy_failure_prevents_signing(self):
        for settings in (dict(GENERATOR_STATUS="36"), dict(CORRUPT="1"),
                         dict(FIXTURE=""), dict(FIXTURE="# Third-Party Dependency Inventory\n")):
            with self.subTest(settings=settings):
                self.assertEqual(self.invoke(success=False, **settings), ["generate"])

    def test_default_notice_path_follows_distribution_directory(self):
        dist = self.root / "other output"
        self.invoke(AETOWER_DIST_DIR=str(dist))
        self.assertEqual((dist / NAME).read_text(), CONTENTS)
        self.assertEqual((dist / "Aetower.app" / RESOURCE).read_text(), CONTENTS)

    def test_smoke_checks_bundled_contents_without_external_file(self):
        self.invoke("smoke-package.sh", "--rebuild", AETOWER_THIRD_PARTY_NOTICES_PATH=str(self.root / "other"))
        external = self.root / "dist" / NAME
        self.assertEqual(external.read_text(), CONTENTS)
        external.unlink()
        self.assertEqual(self.invoke("smoke-package.sh"), ["--verify"])
        bundled = self.root / "dist/Aetower.app" / RESOURCE
        for text in ("", "## Upstream license texts\n", "# Third-Party Dependency Inventory\n"):
            bundled.write_text(text)
            self.assertEqual(self.invoke("smoke-package.sh", success=False), [])
