"""Provider status and errors must retire with the credential that produced them."""
from pathlib import Path
import unittest

UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def unguarded(source):
    for method in ("refreshRepositoryGitHubStatus", "refreshRepositoryCloudflareStatus",
                   "rerunRepositoryWorkflow", "redeployRepositoryCloudflare",
                   "publishRepositoryGitHubProviderStatus", "publishRepositoryCloudflareProviderStatus"):
        body = source.partition("func " + method + "(")[2].partition("\n    }")[0]
        first_use = min((body.index(t) for t in ("repositoryProject(forRepoRoot:", "providerRequests.")
                         if t in body), default=len(body))
        if "synchronizeProvider(" not in body[:first_use]:
            yield method


class ProviderScopeTests(unittest.TestCase):
    def test_retire_reads_and_errors_in_all_windows(self):
        state = (UI / "AppState.swift").read_text()
        self.assertEqual(list(unguarded(state)), [])
        self.assertIn("project.applyingEdits", state)
        for provider in ("github", "cloudflare"):
            self.assertIn(f"ProviderCredentialAuthority.{provider}.observe", state)
        retire = state.partition("func retireProvider(")[2].partition("\n    }")[0]
        for field in ("repositoryProjectGitHubErrorsByRoot.removeAll()",
                      "repositoryProjectCloudflareErrorsByKey.removeAll()",
                      "invalidateProviderRequests()", "repositorySummaryInputsGeneration"):
            self.assertIn(field, retire)
        authority = (UI / "ProviderCredentialAuthority.swift").read_text()
        self.assertIn("expiresAtMillis", authority)
        self.assertIn("weak var owner", authority)
        self.assertEqual(authority.count("revision = UUID()"), 2)

    def test_missing_credential_check_before_cached_return(self):
        self.assertIn("refreshRepositoryGitHubStatus", list(unguarded(
            "func refreshRepositoryGitHubStatus() { let p = repositoryProject(forRepoRoot: key) }")))
