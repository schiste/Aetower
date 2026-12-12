from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/RepositoryCloudflareProviderClient.swift"
FORBIDDEN = re.compile(r"""(?s)try await (?:http\.)?transport\(request\).*try await (?:http\.)?transport\(request\)""")


class ProviderResponseTests(unittest.TestCase):
    def test_source(self):
        for source in (SOURCE, SOURCE.with_name("RepositoryGitHubProviderClient.swift")):
            with self.subTest(source=source.name):
                self.assertIsNone(FORBIDDEN.search(source.read_text()))

    def test_synthetic_violation(self):
        self.assertRegex("try await http.transport(request)\ntry await http.transport(request)", FORBIDDEN)
