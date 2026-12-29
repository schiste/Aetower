"""Prevent copying a password into command history during release setup."""

from pathlib import Path
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
INLINE = re.compile(r"(?:notarytool\s+store-credentials\b[^\n]*--password\b"
                    r"|store-notary-credentials\.sh\s+(?:\S+\s+){3}\S+)")


class NotaryTests(unittest.TestCase):
    def test_examples_are_interactive(self):
        for path in (ROOT / "docs").glob("*.md"):
            source = path.read_text().replace("\\\n", " ")
            for line, text in enumerate(source.splitlines(), 1):
                self.assertIsNone(INLINE.search(text), f"{path.name}:{line} contains a password argument")
        self.assertRegex("xcrun notarytool store-credentials demo --password demo", INLINE)
        self.assertRegex("sh scripts/store-notary-credentials.sh a b c d", INLINE)

    def test_interactive_flow(self):
        with tempfile.TemporaryDirectory() as temp:
            fake = Path(temp) / "xcrun"
            fake.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
            fake.chmod(0o700)
            args = ["sh", str(ROOT / "scripts/store-notary-credentials.sh"),
                    "demo", "account", "team"]
            result = subprocess.run(args, env={"PATH": temp + ":/usr/bin:/bin"},
                                    check=True, capture_output=True, text=True)
            self.assertEqual(result.stdout.splitlines(),
                             ["notarytool", "store-credentials", "demo", "--apple-id", "account", "--team-id", "team"])
            self.assertEqual(result.stderr, "")
