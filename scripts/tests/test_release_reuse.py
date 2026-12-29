"""Exercise the release wrappers with only fixture files and local stand-ins."""
from pathlib import Path
import hashlib
import re
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
BUILD = (
    "release-preflight", "package-macos", "generate-third-party-notices", "generate-sparkle-appcast",
    "package-macos-pkg", "package-macos-dmg", "generate-homebrew-cask",
    "generate-source-archive",
)
MATRIX = "verify-sparkle-distribution-matrix"
PREPARE = ["prepare-release-payload", "prepare-cloudflare-site"]


def check_ownership(preview, candidate):
    duplicate = re.findall(r"/scripts/((?:generate-|package-macos|release-preflight)[\w-]*)\.sh", preview)
    if duplicate:
        raise AssertionError("preview repeats release steps: " + ", ".join(duplicate))
    if not re.search(r'if \[ "\$PREFLIGHT_ONLY" -eq 1 \]; then\s+sh "[^"]*/release-preflight.sh"', candidate):
        raise AssertionError("only a preflight-only candidate may run preflight directly")


class ReleaseGateTests(unittest.TestCase):
    def test_build_ownership(self):
        check_ownership((SCRIPTS / "release-public-preview.sh").read_text(),
                        (SCRIPTS / "release-candidate.sh").read_text())

    def test_rejects_duplicate_calls(self):
        with self.assertRaisesRegex(AssertionError, "package-macos-pkg"):
            check_ownership('sh "$ROOT/scripts/package-macos-pkg.sh"', "")
        with self.assertRaisesRegex(AssertionError, "preflight-only"):
            check_ownership("", 'sh "$ROOT/scripts/release-preflight.sh"')


class ReleaseReuseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="release reuse ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.events = self.root / "events"
        self.scripts = self.root / "scripts"
        self.scripts.mkdir()
        for name in ("release-environment.sh", "release.sh", "release-candidate.sh", "release-public-preview.sh"):
            shutil.copyfile(SCRIPTS / name, self.scripts / name)
        # None of the actual packaging, signing, publishing or network scripts
        # are present in this checkout. Only a fixed installer probe is allowed.
        security = self.scripts / "security"
        security.write_text("#!/bin/sh\nexit 1\n")
        security.chmod(0o755)
        self.config = self.root / "fixture.env"
        self.config.write_text(
            "AETOWER_SIGN_IDENTITY=fixture\nAETOWER_VERSION=1.0\nAETOWER_BUILD_NUMBER=42\n"
            "AETOWER_RELEASE_WITH_PKG=1\nAETOWER_RELEASE_WITH_DMG=1\n"
        )
        self.env = {
            "PATH": f"{self.scripts}:/usr/bin:/bin",
            "AETOWER_RELEASE_ENV_FILE": str(self.config),
            "AETOWER_INSTALLER_SIGN_IDENTITY": "fixture",
            "EVENTS": str(self.events),
        }
        for name in (*BUILD, MATRIX, *PREPARE):
            (self.scripts / f"{name}.sh").write_text(
                'set -eu\nname=${0##*/}\nname=${name%.sh}\n'
                'printf "%s %s\\n" "$name" "$*" >> "$EVENTS"\n'
                'if [ "$name" = "${FAIL_STEP:-}" ]; then exit 31; fi\n'
                'if [ "$name" = package-macos ]; then sh scripts/generate-third-party-notices.sh; fi\n'
                'if [ "$name" = prepare-release-payload ]; then\n'
                '  printf "%s %s\\n" "$AETOWER_INCLUDE_DMG_IN_SITE" "$AETOWER_INCLUDE_PKG_IN_SITE" > selections\n'
                'fi\n'
            )
        self.dist = self.root / "dist"
        self.files = [
            "Aetower.app/Contents/Resources/THIRD-PARTY-NOTICES.md",
            "Aetower.app/Contents/Info.plist", "Aetower.zip", "appcast/appcast.xml",
            "appcast/Aetower-1.0-42.zip", "homebrew/Casks/aetower.rb",
            "source/Aetower-source.tar.gz", "source/Aetower-1.0-42-source.tar.gz",
            "THIRD-PARTY-NOTICES.md", "Aetower.dmg", "Aetower.pkg",
        ]
        for path in self.files:
            artifact = self.dist / path
            artifact.parent.mkdir(parents=True, exist_ok=True)
            artifact.write_text("existing fixture")
            if path.endswith(".tar.gz"):
                checksum = hashlib.sha256(artifact.read_bytes()).hexdigest()
                Path(f"{artifact}.sha256").write_text(f"{checksum}  {artifact}\n")

    def invoke(self, *args, script="release-public-preview", success=True):
        self.events.write_text("")
        result = subprocess.run(
            ["sh", str(self.scripts / f"{script}.sh"), *args],
            cwd=self.root, env=self.env, capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return [line.rstrip() for line in self.events.read_text().splitlines()]

    def test_build_once_and_reuse_without_any_producers(self):
        expected = [MATRIX + " --require-dmg --require-pkg", *PREPARE]
        self.assertEqual(self.invoke(), [*BUILD, *expected])
        self.assertEqual(self.invoke("--prepare-only"), expected)
        self.assertEqual(self.invoke("--prepare-only", "--skip-matrix"), PREPARE)
        self.assertEqual(self.invoke("--preflight-only", script="release-candidate"), ["release-preflight"])

    def test_omissions_survive_candidate_environment_reload(self):
        for omitted in ("pkg", "dmg"):
            required = "dmg" if omitted == "pkg" else "pkg"
            outputs = [stage for stage in BUILD if stage != f"package-macos-{omitted}"]
            steps = self.invoke("--without-" + omitted)
            self.assertEqual(steps, [*outputs, MATRIX + " --require-" + required, *PREPARE])
            self.assertEqual((self.root / "selections").read_text().strip(),
                             "1 0" if omitted == "pkg" else "0 1")
        for name in ("Aetower.pkg", "Aetower.dmg"):
            (self.dist / name).unlink()
        self.assertEqual(self.invoke("--prepare-only", "--without-pkg", "--without-dmg"),
                         [MATRIX, *PREPARE])

    def test_missing_installer_identity_never_reuses_stale_package(self):
        del self.env["AETOWER_INSTALLER_SIGN_IDENTITY"]
        self.assertTrue((self.dist / "Aetower.pkg").is_file())
        self.assertNotIn("prepare-release-payload", self.invoke("--skip-matrix", success=False))
        standalone = [step for step in BUILD if step != "package-macos-pkg"]
        self.assertEqual(self.invoke(script="release"), standalone)
        self.assertEqual(self.invoke(script="release-candidate"), standalone)
        self.assertEqual(self.invoke("--without-pkg", "--skip-matrix"), [*standalone, *PREPARE])
        self.env.update(AETOWER_ALLOW_UNSIGNED_PKG="1", AETOWER_NOTARIZE_PKG="0")
        self.assertEqual(self.invoke(script="release"), list(BUILD))
        self.assertEqual(self.invoke(success=False), ["release-preflight"])

    def test_explicit_choices_override_file_defaults(self):
        self.config.write_text(self.config.read_text().replace("WITH_PKG=1", "WITH_PKG=0")
                               .replace("WITH_DMG=1", "WITH_DMG=0"))
        self.assertEqual(self.invoke("--prepare-only"), [MATRIX, *PREPARE])
        self.env["AETOWER_RELEASE_WITH_PKG"] = "1"
        self.assertEqual(self.invoke("--with-dmg"), [*BUILD, MATRIX + " --require-dmg --require-pkg", *PREPARE])
        self.env["AETOWER_RELEASE_WITH_DMG"] = "invalid"
        self.assertEqual(self.invoke(success=False), [])

    def test_reuse_checks_required_products_even_without_matrix(self):
        for name in self.files:
            with self.subTest(name=name):
                artifact = self.dist / name
                artifact.unlink()
                self.assertEqual(self.invoke("--prepare-only", "--skip-matrix", success=False), [])
                artifact.write_text("existing fixture")
        (self.dist / "Aetower.pkg").write_bytes(b"")
        self.assertEqual(self.invoke("--prepare-only", success=False), [])
        self.assertEqual(self.invoke("--skip-matrix", success=False), list(BUILD))

    def test_reuse_rejects_mixed_versions_and_modified_archives(self):
        for name in ("THIRD-PARTY-NOTICES.md", "source/Aetower-source.tar.gz.sha256", "source/Aetower-1.0-42-source.tar.gz",
                     "source/Aetower-source.tar.gz", "Aetower.zip"):
            with self.subTest(name=name):
                artifact = self.dist / name
                original = artifact.read_bytes()
                artifact.write_bytes(b"stale")
                self.assertEqual(self.invoke("--prepare-only", "--skip-matrix", success=False), [])
                artifact.write_bytes(original)

    def test_producer_and_matrix_failures_stop_before_payload(self):
        for step in ("release-preflight", "generate-third-party-notices",
                     "package-macos-dmg", "package-macos-pkg", MATRIX):
            self.env["FAIL_STEP"] = step
            events = self.invoke(success=False)
            self.assertEqual(events[-1].split()[0], step)
            self.assertNotIn("prepare-release-payload", events)

    def stage_offline(self):
        self.payload = self.root / "staged payload"
        self.reads = self.root / "bundle reads"
        self.env.update(AETOWER_SKIP_PAYLOAD_SYNC="1", AETOWER_CLOUDFLARE_RELEASES_DIR=str(self.payload),
                        READS=str(self.reads))
        headers = self.root / "infra/releases-pages/_headers"
        headers.parent.mkdir(parents=True)
        headers.write_text("fixture")
        for name in ("prepare-release-payload.sh", "release-bundle-metadata.sh"):
            source = (SCRIPTS / name).read_text().replace("/usr/libexec/PlistBuddy", "fixture-plist")
            (self.scripts / name).write_text(source)
        probe = self.scripts / "fixture-plist"
        probe.write_text("""#!/bin/sh
set -eu
[ -f "$3" ] || exit 1
printf '%s\\n' "$3" >> "$READS"
case "$2" in
    'Print :CFBundleShortVersionString') echo "${PLIST_VERSION:-1.0}" ;;
    'Print :CFBundleVersion') echo "${PLIST_BUILD:-42}" ;;
    *) exit 2 ;;
esac
""")
        probe.chmod(0o755)

    def test_reuse_honors_configured_paths(self):
        self.stage_offline()
        moved = self.root / "custom artifacts"
        self.dist.rename(moved)
        self.env["AETOWER_DIST_DIR"] = str(moved)
        alternate = moved / "custom disk.dmg"
        (moved / "Aetower.dmg").rename(alternate)
        self.env["AETOWER_DMG_PATH"] = str(alternate)
        app = moved / "other.app"
        (moved / "Aetower.app").rename(app)
        archive = moved / "matrix zip.zip"
        (moved / "Aetower.zip").rename(archive)
        (moved / "Aetower.zip").write_bytes(b"stale")
        self.env.update(AETOWER_APP_DIR=str(app), AETOWER_ZIP_PATH=str(archive))
        self.assertEqual(self.invoke("--prepare-only"), [MATRIX + " --require-dmg --require-pkg", PREPARE[-1]])
        self.assertEqual(self.reads.read_text().splitlines(), [str(app / "Contents/Info.plist")] * 2)
        for suffix in ("dmg", "pkg", "zip"):
            self.assertEqual((self.payload / f"releases/Aetower-1.0-42.{suffix}").read_text(), "existing fixture")
        self.assertEqual((self.payload / "releases/Aetower.zip").read_bytes(), archive.read_bytes())
        self.invoke(script="prepare-release-payload")
        self.assertEqual((self.payload / "releases/Aetower.zip").read_bytes(), archive.read_bytes())

    def test_bundle_mismatch_stops_before_staging_even_without_installers(self):
        self.stage_offline()
        self.payload.mkdir()
        sentinel = self.payload / "untouched"
        sentinel.write_text("preserved")
        for key in ("PLIST_VERSION", "PLIST_BUILD"):
            self.env[key] = "999"
            self.assertEqual(self.invoke("--prepare-only", "--skip-matrix", "--without-pkg",
                                         "--without-dmg", success=False), [])
            del self.env[key]
            self.assertEqual(sentinel.read_text(), "preserved")

    def test_overlapping_output_never_clears_inputs(self):
        self.stage_offline()
        self.env["AETOWER_CLOUDFLARE_RELEASES_DIR"] = str(self.dist)
        self.invoke(script="prepare-release-payload", success=False)
        self.assertEqual((self.dist / "Aetower.zip").read_text(), "existing fixture")

    def test_staging_rejects_case_and_unicode_aliases(self):
        self.stage_offline()
        appcast = self.dist / "Café"
        (self.dist / "appcast").rename(appcast)
        self.env["AETOWER_APPCAST_DIR"] = str(appcast)
        for alias in ("CAFÉ", "Cafe\u0301", "café/nested"):
            with self.subTest(alias=alias):
                self.env["AETOWER_CLOUDFLARE_RELEASES_DIR"] = str(self.dist / alias)
                self.invoke(script="prepare-release-payload", success=False)
                self.assertEqual((appcast / "appcast.xml").read_text(), "existing fixture")
