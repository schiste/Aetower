"""Verify all release readers use the same literal Homebrew metadata."""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
HELPER = SCRIPTS / "cask-metadata.sh"
READERS = {
    "verify-sparkle-distribution-matrix.sh": "$HOMEBREW_CASK_PATH",
    "verify-published-release.sh": "$TMP_DIR/aetower.rb",
    "mirror-live-release-payload.sh": "$CASK",
}
SHA = "0123456789abcdef" * 4
VERSION = 'version "1.2_rc-1,01.02.3"'
DIGEST = f'sha256 "{SHA}"'


def uses_shared_parser(source, path):
    return (
        source.count(f'. "$ROOT/scripts/{HELPER.name}"') == 1
        and source.count(f'read_cask_metadata "{path}"') == 1
        and not re.search(r"\bCASK_(?:VERSION|SHA(?:256)?)=", source)
        and '"$CASK_VERSION"' in source and '"$CASK_SHA256"' in source
    )


class CaskMetadataTests(unittest.TestCase):
    def test_consumers_share_one_parser(self):
        for name, path in READERS.items():
            with self.subTest(script=name):
                self.assertTrue(uses_shared_parser((SCRIPTS / name).read_text(), path))

    def test_synthetic_second_reader_fails_gate(self):
        source = ('. "$ROOT/scripts/cask-metadata.sh"\nread_cask_metadata "$CASK"\n'
                  'verify "$CASK_VERSION" "$CASK_SHA256"\n')
        self.assertTrue(uses_shared_parser(source, "$CASK"))
        for key in ("VERSION", "SHA", "SHA256"):
            self.assertFalse(uses_shared_parser(source + f'CASK_{key}="$(grep value "$CASK")"', "$CASK"))


class OfflineCaskTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="cask metadata ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.cask = self.root / "aetower fixture.rb"

    def parse(self):
        return subprocess.run(
            ["/bin/sh", "-eu", "-c",
             '. "$1"; read_cask_metadata "$2"; printf "%s|%s\\n" "$CASK_VERSION" "$CASK_SHA256"',
             "fixture", HELPER, self.cask], text=True, capture_output=True, timeout=5,
        )

    def test_real_generator_format(self):
        scripts = self.root / "scripts"
        scripts.mkdir()
        generator = scripts / "generate-homebrew-cask.sh"
        shutil.copyfile(SCRIPTS / generator.name, generator)
        (scripts / "release-bundle-metadata.sh").write_text(
            'read_release_bundle_metadata() { VERSION="1.2_rc-1"; BUILD_NUMBER="01.02.3"; }\n'
        )
        for tool in ("dirname", "mkdir", "cat", "awk"):
            (scripts / tool).symlink_to(shutil.which(tool))
        stub = scripts / "shasum"
        stub.write_text(f'#!/bin/sh\necho "{SHA}  $3"\n')
        stub.chmod(0o755)
        archive = self.root / "dist/appcast/Aetower-1.2_rc-1-01.02.3.zip"
        archive.parent.mkdir(parents=True)
        archive.touch()
        subprocess.run(["/bin/sh", generator], check=True, capture_output=True, timeout=5,
                       env={"PATH": str(scripts), "AETOWER_HOMEBREW_CASK_PATH": str(self.cask)})
        result = self.parse()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"1.2_rc-1,01.02.3|{SHA}\n")

    def test_comments_and_whitespace(self):
        self.cask.write_text(f'  # version "old,2"\n\tversion\t"0.54,497"  \r\n  {DIGEST}\r\n')
        result = self.parse()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"0.54,497|{SHA}\n")

    def test_mirror_can_collect_failures_without_reusing_old_metadata(self):
        self.cask.write_text(f"{VERSION}\n{DIGEST}\n")
        result = subprocess.run(
            ["/bin/sh", "-eu", "-c",
             '. "$1"; read_cask_metadata "$2"; read_cask_metadata /dev/null && exit 2; '
             'test -z "$CASK_VERSION$CASK_SHA256"', "fixture", HELPER, self.cask],
            text=True, capture_output=True, timeout=5,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_missing_ambiguous_or_malformed_metadata_stops_before_use(self):
        for contents in (
            None, "", VERSION, DIGEST, f"{VERSION}\n{DIGEST}\n{VERSION}",
            f"{VERSION}\n{DIGEST}\n{DIGEST}", f"{VERSION}\n{DIGEST}\nversion :latest",
            f"{VERSION}\n{DIGEST}\nsha256(:no_check)", f"{VERSION} + suffix\n{DIGEST}",
            f"{VERSION}\n{DIGEST} if condition", f"{VERSION}\nsha256 :no_check",
            *(f'version "{value}"\n{DIGEST}' for value in
              ("../escape,1", "-rc,1", "x", "x,", ",1", "x,1..2", "x,1.", "x,.1", "x,1,2", "x,b")),
            *(f'{VERSION}\nsha256 "{value}"' for value in (SHA[:-1], SHA + "0", "g" * 64, "")),
        ):
            with self.subTest(contents=contents):
                if contents is not None:
                    self.cask.write_text(contents + "\n")
                result = self.parse()
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertIn("Homebrew cask metadata", result.stderr)
