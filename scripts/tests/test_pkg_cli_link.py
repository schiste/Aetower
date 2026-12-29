"""Exercise the PKG postinstall script only in disposable directory trees."""
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


SOURCE = Path(__file__).resolve().parents[1] / "package-macos-pkg.sh"
HELPER = "/Applications/Aetower.app/Contents/Helpers/aetower"
BIN = "/usr/local/bin"


def postinstall():
    body = SOURCE.read_text().split("<<'POSTINSTALL'\n", 1)[1]
    return body.split("\nPOSTINSTALL", 1)[0]


def check(body):
    commands = "\n".join(line for line in body.splitlines() if not line.lstrip().startswith("#"))
    if re.search(r"\b(?:rm|unlink|mv|sudo)\b|(?:^|[\s/])ln\s+-(?!s\s)", commands):
        raise AssertionError("postinstall cannot replace entries or elevate")
    if 'cd -P "$BIN"' not in commands or '$(pwd -P)' not in commands:
        raise AssertionError("verify the pinned destination directory")
    if commands.count('/bin/ln -s "$CLI" ./') != 1:
        raise AssertionError("link into the parent directory without force")
    if re.search(r'^\s*"?\$CLI\b', commands, re.M):
        raise AssertionError("do not run a bundled helper as root")


class PkgLinkTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory(prefix="pkg cli ")
        self.addCleanup(root.cleanup)
        self.root = Path(root.name).resolve()
        self.bin = self.root / "bin"
        self.path = self.bin / "aetower"
        self.helper = self.root / "app" / "aetower"
        self.helper.parent.mkdir()
        self.helper.write_text('#!/bin/sh\ntouch "$FIXTURE/executed"\n')
        self.helper.chmod(0o700)

    def invoke(self, before_link=""):
        body = postinstall().replace(HELPER, "$FIXTURE/app/aetower").replace(BIN, "$FIXTURE/bin")
        self.assertNotIn("/usr/local/", body)
        self.assertNotIn("/Applications/", body)
        self.assertIn('CLI="$FIXTURE/app/aetower"', body)
        self.assertIn('BIN="$FIXTURE/bin"', body)
        if before_link:
            self.assertIn("/bin/ln ", body)
            body = body.replace("/bin/ln ", before_link + "\n    /bin/ln ")
        subprocess.run(["/bin/sh"], input=body, text=True, cwd=self.root, timeout=3,
                       env={"FIXTURE": str(self.root), "PATH": "/bin:/usr/bin"}, check=True)
        self.assertFalse((self.root / "executed").exists())

    def test_create_only(self):
        check(postinstall())
        for unsafe in ("ln -sf", "/bin/ln -fs", "sudo ln -s", 'rm "$LINK"', '"$CLI" install'):
            with self.subTest(unsafe=unsafe), self.assertRaises(AssertionError):
                check(postinstall() + "\n" + unsafe)

    def test_missing_helper(self):
        self.helper.unlink()
        self.invoke()
        self.assertFalse(self.path.is_symlink())

    def test_repeat_install(self):
        self.invoke()
        inode = self.path.lstat().st_ino
        self.invoke()
        self.assertEqual(self.path.lstat().st_ino, inode)
        self.assertEqual(self.path.readlink(), self.helper)

    def test_preserve_file_and_directory(self):
        self.bin.mkdir()
        self.path.write_text("owned")
        self.invoke()
        self.assertEqual(self.path.read_text(), "owned")
        self.path.unlink()
        self.path.mkdir()
        self.invoke()
        self.assertEqual(list(self.path.iterdir()), [])

    def test_preserve_foreign_dangling_and_directory_symlinks(self):
        self.bin.mkdir()
        target = self.root / "owner"
        self.path.symlink_to(target)
        self.invoke()
        self.assertEqual(self.path.readlink(), target)
        target.write_text("owned")
        self.invoke()
        self.assertEqual(self.path.readlink(), target)
        target.unlink()
        target.mkdir()
        self.invoke()
        self.assertEqual(self.path.readlink(), target)
        self.assertEqual(list(target.iterdir()), [])

    def test_competing_writer_wins(self):
        self.invoke('printf concurrent > "$BIN/aetower"')
        self.assertEqual(self.path.read_text(), "concurrent")

    def test_parent_swap_cannot_redirect_link(self):
        other = self.root / "other"
        other.mkdir()
        self.invoke('mv "$BIN" "$FIXTURE/old" && ln -s "$FIXTURE/other" "$BIN"')
        self.assertTrue(self.bin.is_symlink())
        self.assertEqual(list(other.iterdir()), [])

    def test_no_indirect_destination(self):
        self.bin.symlink_to(self.root)
        self.invoke()
        self.assertFalse(self.path.is_symlink())
