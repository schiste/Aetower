"""Both project link surfaces must use the same host and remote grammar."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
BYPASS = re.compile(r'\.(?:contains|hasPrefix|hasSuffix)\("[^"]*github\.com', re.I)


class GitHubRemoteChecks(unittest.TestCase):
    def test_view_inference(self):
        for name in ("RepositoryView.swift", "ProjectsView.swift"):
            source = (UI / name).read_text()
            with self.subTest(view=name):
                lines = [1 + source.count("\n", 0, m.start()) for m in BYPASS.finditer(source)]
                self.assertFalse(lines, f"{name}:{lines}: parse a remote, never search for a host substring")
                self.assertTrue("GitHubRepositoryRemote.link(" in source)

    def test_lookalike(self):
        self.assertRegex('remote.contains("github.com")', BYPASS)
        self.assertRegex('origin.hasPrefix("https://github.com")', BYPASS)
