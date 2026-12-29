"""Check the AppState call sites as well as the Swift request-ownership tests."""

from pathlib import Path
import unittest


APP = (Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/AppState.swift").read_text()


def body(name):
    return APP.split("func " + name + "(", 1)[1].split("\n    }", 1)[0]


def ordered(method, *steps):
    for step in steps:
        _, found, method = method.partition(step)
        if not found:
            return False
    return True


class ProviderOwnershipTests(unittest.TestCase):
    def test_synthetic_late_reservation(self):
        self.assertFalse(ordered("Task.detached { providerRequests.reserve(",
                                 "providerRequests.reserve(", "Task.detached"))

    def test_posts_reserve_before_dispatch_and_finish_before_effects(self):
        for submit, settle in (("rerunRepositoryWorkflow", "applyWorkflowRerunResult"),
                               ("redeployRepositoryCloudflare", "applyCloudflareRedeployResult")):
            with self.subTest(method=submit):
                self.assertTrue(ordered(body(submit), "repositoryProject(forRepoRoot:",
                                        "guard let mutation = providerRequests.reserve(",
                                        "Task.detached", "mutation: mutation"))
                self.assertTrue(ordered(body(settle), "guard providerRequests.finish(",
                                        "repositoryProject(forRepoRoot:", "else { return }", "if let error"))

    def test_status_owners_settle_once(self):
        for provider in ("GitHub", "Cloudflare"):
            with self.subTest(provider=provider):
                self.assertTrue(ordered(body(f"refreshRepository{provider}Status"),
                                        "providerRequests.beginRead(", "Task.detached"))
                self.assertTrue(ordered(body(f"publishRepository{provider}ProviderStatus"),
                                        "guard let ticket = providerRequests.takeRead(", ".remove(",
                                        "ticket.matches(project)", "RepositoryProjectStore.upsert("))
        self.assertTrue(ordered(body("publishRepositoryStorageDetail"),
                                "guard repositoryDetailRunIDs[key] == runID",
                                "repositoryDetailRunIDs[key] = nil"))

    def test_project_changes_and_stop_retire_owners(self):
        for method in ("upsertRepositoryProject", "removeRepositoryProject"):
            self.assertTrue(ordered(body(method), "repositoryProjects =", "invalidateProviderRequests()"))
        before_cancel = body("stop").split("repositoryScorecardTasks.values", 1)[0]
        self.assertIn("providerRequests.stop()", before_cancel)
        for key in ("ScorecardRunIDs", "ScorecardLoadingRoots", "DetailRunIDs", "DetailLoadingRoots",
                    "ProjectGitHubLoadingRoots", "ProjectCloudflareLoadingKeys"):
            self.assertIn(f"repository{key}.removeAll()", before_cancel)
