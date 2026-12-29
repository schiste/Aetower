"""Exercise source packaging only against a disposable repository and fake mirror."""

import hashlib
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
GENERATOR = "generate-source-archive.sh"
PAYLOAD = "prepare-release-payload.sh"


def hazards(generator, payload):
    if re.search(r"rm\s+-[a-zA-Z]*[rR][a-zA-Z]*\s+", generator):
        yield "recursive source directory removal"
    if re.search(r"\|\s*gzip\b", generator):
        yield "gzip hides git archive errors in POSIX sh"
    if "AETOWER_DIST_DIR" not in generator:
        yield "missing distribution directory override"
    if re.search(r'\$\{?SOURCE_ARCHIVE_DIR\}?"?/\*', payload):
        yield "unrestricted source overlay"


class SourceGuard(unittest.TestCase):
    def test_release_scripts(self):
        self.assertEqual(list(hazards((SCRIPTS / GENERATOR).read_text(), (SCRIPTS / PAYLOAD).read_text())), [])

    def test_negative_control(self):
        bad = 'rm -rf "$OUTPUT_DIR"\ngit archive HEAD | gzip -n'
        self.assertEqual(list(hazards(bad, 'cp "$SOURCE_ARCHIVE_DIR"/* "$OUT"')), [
            "recursive source directory removal", "gzip hides git archive errors in POSIX sh",
            "missing distribution directory override", "unrestricted source overlay",
        ])


class SourceArchive(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="source archive ")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.dist = self.root / "custom dist"
        self.output = self.dist / "source"
        self.payload = self.root / "payload"
        self.scripts = self.root / "scripts"
        self.scripts.mkdir()
        self.env = {
            "HOME": str(self.root), "GIT_CONFIG_NOSYSTEM": "1",
            "PATH": f"{self.scripts}:/usr/bin:/bin",
            "AETOWER_VERSION": "1.2", "AETOWER_BUILD_NUMBER": "03",
            "AETOWER_DIST_DIR": str(self.dist),
            "AETOWER_CLOUDFLARE_RELEASES_DIR": str(self.payload),
        }
        for script in (GENERATOR, PAYLOAD, "release-bundle-metadata.sh", "release-environment.sh"):
            shutil.copyfile(SCRIPTS / script, self.scripts / script)
        (self.root / "tracked").write_text("committed")
        for args in (["init", "-q", "--template="], ["add", "tracked"],
                     ["-c", "user.name=fixture", "-c", "user.email=fixture@example.org", "commit", "-qm", "test"]):
            subprocess.run(["git", *args], env=self.env, cwd=self.root, check=True, timeout=5)

    def invoke(self, script=GENERATOR, success=True, **extra):
        result = subprocess.run(["sh", self.scripts / script], cwd=self.root, env={**self.env, **extra},
                                timeout=5, capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result

    def test_dist_override_and_portable_checksums(self):
        self.invoke()
        versioned = "Aetower-1.2-03-source.tar.gz"
        latest = "Aetower-source.tar.gz"
        data = (self.output / versioned).read_bytes()
        self.assertEqual((self.output / latest).read_bytes(), data)
        with tarfile.open(self.output / latest) as archive:
            self.assertEqual(archive.getnames(), ["Aetower-1.2-03-source", "Aetower-1.2-03-source/tracked"])
        for name in (latest, versioned):
            self.assertEqual((self.output / f"{name}.sha256").read_text(),
                             f"{hashlib.sha256(data).hexdigest()}  {name}\n")
        self.invoke()
        self.assertEqual((self.output / latest).read_bytes(), data)

    def test_failed_producer_preserves_previous_files(self):
        self.env["AETOWER_SOURCE_ARCHIVE_DIR"] = str(self.output)
        self.output.mkdir(parents=True)
        for name in ("Aetower-source.tar.gz", "Aetower-1.2-03-source.tar.gz"):
            (self.output / name).write_bytes(b"old")
            (self.output / f"{name}.sha256").write_bytes(b"old hash")
        (self.output / "unrelated").touch()
        previous = {f.name: f.read_bytes() for f in self.output.iterdir()}
        for command in ("git", "gzip", "shasum"):
            with self.subTest(command=command):
                tool = self.scripts / command
                passthrough = '[ "$3" = archive ] || exec /usr/bin/git "$@"\n' if command == "git" else ""
                tool.write_text(f"#!/bin/sh\n{passthrough}printf partial\nexit 19\n")
                tool.chmod(0o755)
                self.assertEqual(self.invoke(success=False).returncode, 19)
                tool.unlink()
                self.assertEqual({f.name: f.read_bytes() for f in self.output.iterdir()}, previous)

    def test_unsafe_names_dirty_tree_and_output_collision(self):
        for key in ("AETOWER_VERSION", "AETOWER_BUILD_NUMBER", "AETOWER_SOURCE_ARCHIVE_PREFIX"):
            self.invoke(success=False, **{key: "../escape"})
        self.output.mkdir(parents=True, exist_ok=True)
        collision = self.output / "Aetower-source.tar.gz"
        collision.symlink_to(self.root, target_is_directory=True)
        self.invoke(success=False, AETOWER_SOURCE_ARCHIVE_DIR=str(self.output))
        self.assertTrue(collision.is_symlink())
        (self.root / "tracked").write_text("dirty")
        self.invoke(success=False, AETOWER_SOURCE_ARCHIVE_DIR=str(self.dist / "other"))

    def test_overlay_only_current_files_after_validation(self):
        self.output = self.root / "source files"
        self.output.mkdir()
        self.env.update(AETOWER_SOURCE_ARCHIVE_DIR=str(self.output), AETOWER_SOURCE_ARCHIVE_PREFIX="Test App")
        historical = "Test App-1.1-02-source.tar.gz"
        (self.output / historical).write_text("stale")
        (self.output / "unrelated").touch()
        self.invoke()
        self.assertTrue((self.output / "unrelated").exists())
        self.assertEqual((self.output / historical).read_text(), "stale")
        for name in ("appcast/appcast.xml", "Aetower.zip", "THIRD-PARTY-NOTICES.md"):
            path = self.dist / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("fixture")
        (self.scripts / "mirror-live-release-payload.sh").write_text(
            'cd "$AETOWER_CLOUDFLARE_RELEASES_DIR" || exit 1\nmkdir releases\n'
            f'echo live > "releases/{historical}"\n')
        self.payload.mkdir()
        del self.env["AETOWER_VERSION"], self.env["AETOWER_BUILD_NUMBER"]
        self.assertIn("missing app bundle", self.invoke(PAYLOAD, success=False).stderr)
        self.assertFalse((self.payload / "releases").exists())
        (self.scripts / "release-bundle-metadata.sh").write_text(
            'read_release_bundle_metadata() { VERSION=1.2; BUILD_NUMBER=03; }\n')
        current = {"Test App" + tag + "-source.tar.gz" + suffix
                   for tag in ("", "-1.2-03") for suffix in ("", ".sha256")}
        for name in current:
            path = self.output / name
            path.rename(self.output / "missing")
            self.invoke(PAYLOAD, success=False)
            self.assertFalse((self.payload / "releases").exists())
            (self.output / "missing").rename(path)
        self.invoke(PAYLOAD)
        releases = self.payload / "releases"
        self.assertEqual({f.name for f in releases.iterdir()}, current | {historical, "Aetower.zip", "appcast.xml"})
        self.assertEqual((releases / historical).read_text(), "live\n")
        for name in current:
            self.assertEqual((releases / name).read_bytes(), (self.output / name).read_bytes())
