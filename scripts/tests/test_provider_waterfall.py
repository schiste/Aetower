from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/RepositoryGitHubProviderClient.swift"
FORBIDDEN = re.compile(r"""let\s+\w+\s*=\s*await\s+fetch(?:OpenPrCount|LatestPullRequests|LatestWorkflowRuns|LatestChecks)\s*\(""")


class ProviderWaterfallTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: provider waterfall: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("let checks = await fetchLatestChecks()", FORBIDDEN)
