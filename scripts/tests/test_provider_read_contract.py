from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/RepositoryCloudflareProviderClient.swift"
FORBIDDEN = re.compile(r"""private func (?:fetchPagesStatus|fetchWorkerStatus|get<T: Decodable>)\([^)]*\btoken:\s*String\?""")


class ProviderReadContractTests(unittest.TestCase):
    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: provider read contract: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("private func fetchPagesStatus(token: String?)", FORBIDDEN)
