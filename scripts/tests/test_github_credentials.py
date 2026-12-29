"""GitHub guest requests use nil. Normalize blank credentials at the two entry points."""
from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/RepositoryGitHubProviderClient.swift"
RECHECK = re.compile(r"\btoken\s*\??\s*\.\s*(?:isEmpty|trimmingCharacters)\b")


class GitHubCredentialTests(unittest.TestCase):
    def test_normalize_at_ingress(self):
        source = SOURCE.read_text()
        for entry, argument in (("fetchStatus", r"request\.token"), ("rerunWorkflow", "token")):
            body = source.split(f"func {entry}(", 1)[1].split("\n    }", 1)[0]
            with self.subTest(entry=entry):
                self.assertIsNotNone(re.search(rf"normalizedOptional\(\s*{argument}\s*\)", body))

    def test_transport_and_status_use_presence(self):
        for number, line in enumerate(SOURCE.read_text().splitlines(), 1):
            if RECHECK.search(line):
                with self.subTest(line=number):
                    self.fail(f"{SOURCE.name}:{number}: use the normalized optional credential")

    def test_rejects_repeated_checks(self):
        self.assertRegex("if let token, !token.isEmpty", RECHECK)
        self.assertRegex("token?.isEmpty == false", RECHECK)
        self.assertNotRegex("hasToken: token != nil", RECHECK)
