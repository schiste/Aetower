"""Screen AppState waits, cancellation and restart before compiling Swift."""

import re
import unittest
from pathlib import Path


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def body(source, name):
    start = re.search(rf"\bfunc {name}(?:<[^>]*>)?\(", source)
    return source[start.end():].partition("\n    }")[0] if start else ""


def issues(state, task):
    if re.search(r"guard let (?:self|owner) else \{ return \}\s+(?:for await|while !Task.isCancelled)", state + task):
        yield "do not hold AppState across a perpetual wait"
    if not re.search(r"deinit\s*\{\s*current\?\.cancel\(\)", task):
        yield "cancel suspended consumers on owner release"
    startup = state.partition("func start(refreshInterval:")[2].partition("\n    }")[0]
    if re.search(r"\bstop\(\)", startup) or "restartStorageScheduledScan()" not in startup:
        yield "keep configured scans across cadence changes and restart"
    stop = body(state, "stop")
    for name in ("persistenceScan", "storageItemsPage", "frontmostTitleProbe"):
        if f"{name}Task?.cancel()" not in stop or f"{name}Task = nil" not in stop:
            yield f"stop and clear {name}Task"
    for field in ("persistenceScan", "storageItemsPage", "selfMemoryAttribution"):
        if f"{field}IsLoading = false" not in stop:
            yield f"reset {field} loading"
    if "storageItemsPageRunID = nil" not in stop:
        yield "invalidate the page request"
    for name in ("storageSituationPollRoots", "storageBacklogDrainDecision"):
        if "??" in body(state, name):
            yield f"end polling when {name} loses its owner"
    for name in ("startStorageSituationMaintenance", "startStorageSituationLiveRefresh"):
        loop = body(state, name)
        if "weak bridge" not in loop or "!Task.isCancelled" not in loop.partition(
            "storageSituationJSON("
        )[2].partition("decodeStorageSituationForBackground")[0]:
            yield f"release bridge between waits and check cancellation after FFI in {name}"
    if "refreshFetchTask.fetch(" not in state or not re.search(
        r"await operation\(\).*?guard !Task\.isCancelled.*?current = nil\s+publish\(", body(task, "fetch"), re.S
    ):
        yield "retired refresh must not clear its successor or publish"
    for name, write in (
        ("finishBrowserTabAutomationRefresh", "browserTabAutomationTask = nil"),
        ("finishFrontmostTitleProbe", "publishFrontmost("),
        ("loadSelfMemoryAttribution", "self.selfMemoryAttribution ="),
        ("loadDiagnosticsQuery", "self.diagnosticsEvents ="),
        ("finishStorageOwnershipRefresh", "storageOwnershipRefreshTask = nil"),
        ("publishStorageSituation", "state?.publishStorageSituation"),
        ("publishStorageBacklogDrainStatus", "state?.publishStorageBacklogDrainStatus"),
    ):
        prefix = body(state, name).partition(write)[0]
        if "!Task.isCancelled" not in prefix.rpartition("await MainActor.run")[2]:
            yield f"check cancellation inside main actor publication in {name}"


class AppStateLifetimeTests(unittest.TestCase):
    def test_task_ownership(self):
        task = UI / "AppStateTask.swift"
        found = list(issues((UI / "AppState.swift").read_text(), task.read_text() if task.exists() else ""))
        self.assertFalse(found, "\n".join(found))

    def test_synthetic_retained_owner(self):
        bad = "Task { [weak self] in guard let self else { return } for await _ in events {} }"
        self.assertIn("do not hold AppState across a perpetual wait", issues(bad, ""))

    def test_synthetic_cancellation_before_hop(self):
        bad = """func loadDiagnosticsQuery() {
        guard !Task.isCancelled else { return }
        await MainActor.run { self.diagnosticsEvents = [] }
    }"""
        self.assertIn(
            "check cancellation inside main actor publication in loadDiagnosticsQuery",
            issues(bad, ""),
        )
