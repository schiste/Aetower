from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/RepositoryCloudflareProviderClient.swift"
FORBIDDEN = re.compile(r"""(?s)try await transport\(request\).*try await transport\(request\)""")


class ProviderResponseTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: provider response: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("try await transport(request)\ntry await transport(request)", FORBIDDEN)
