"""Screen AppState waits, cancellation and restart before compiling Swift."""

import re
import unittest
from pathlib import Path


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def body(source, name):
    start = re.search(rf"\bfunc {name}(?:<[^>]*>)?\(", source)
    return source[start.end():].partition("\n    }")[0] if start else ""


def issues(state, task, pager=""):
    if re.search(r"guard let (?:self|owner) else \{ return \}\s+(?:for await|while !Task.isCancelled)", state + task):
        yield "do not hold AppState across a perpetual wait"
    if not re.search(r"deinit\s*\{\s*current\?\.cancel\(\)", task):
        yield "cancel suspended consumers on owner release"
    startup = state.partition("func start(refreshInterval:")[2].partition("\n    }")[0]
    if re.search(r"\bstop\(\)", startup) or "restartStorageScheduledScan()" not in startup:
        yield "keep configured scans across cadence changes and restart"
    stop = body(state, "stop")
    for name in ("persistenceScan", "frontmostTitleProbe"):
        if f"{name}Task?.cancel()" not in stop or f"{name}Task = nil" not in stop:
            yield f"stop and clear {name}Task"
    for field in ("persistenceScan", "selfMemoryAttribution"):
        if f"{field}IsLoading = false" not in stop:
            yield f"reset {field} loading"
    if "storageItemsPager.stop()" not in stop:
        yield "forward AppState.stop to the storage pager"
    if "storageItemsPager.load(" not in body(state, "loadStorageItemsPage"):
        yield "delegate requests to the storage pager"
    for field in ("page", "isLoading", "errorMessage"):
        if f"currentStorageItemsPager?.{field}" not in state:
            yield f"scope {field} to the current storage report"
    if not re.search(r"phase = \.idle\s+task\.cancel\(\)", body(pager, "stop")):
        yield "invalidate the page and clear loading before cancelling"
    if "current = nil" not in body(task, "cancel") or "current?.cancel()" not in body(task, "cancel"):
        yield "cancel and clear the AppStateTask slot"
    if "task.fetch(owner: self" not in pager or "BridgeReadQueue(" not in pager:
        yield "keep page reads on the bridge queue with weak task ownership"
    if "StorageItemsPageMainActorPublisher" in state or "storageItemsPageTask" in state:
        yield "remove detached page ownership from AppState"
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
    def test_shared_view_visibility(self):
        state = (UI / "AppState.swift").read_text()
        for panel in ("History", "Diagnostics"):
            view = (UI / f"{panel}View.swift").read_text()
            with self.subTest(panel=panel):
                self.assertTrue("@State private var visibilityOwner = UUID()" in view,
                                f"each {panel} view needs its own visibility owner")
                for flag in ("true", "false"):
                    self.assertTrue(f"state.set{panel}Visible({flag}, owner: visibilityOwner)" in view)
                self.assertTrue(f"public func set{panel}Visible(_ visible: Bool)" in state)
                self.assertTrue(f"guard {panel.lower()}Visibility.set(visible, owner: owner)" in state)

    def test_task_ownership(self):
        task = UI / "AppStateTask.swift"
        pager = UI / "StorageItemsPager.swift"
        found = list(issues((UI / "AppState.swift").read_text(), task.read_text(),
                            pager.read_text() if pager.exists() else ""))
        self.assertFalse(found, "\n".join(found))

    def test_synthetic_pager_stop_must_invalidate_before_cancellation(self):
        wrong_order = """func stop() {
        task.cancel()
        phase = .idle
    }"""
        found = list(issues("func stop() {}", "", wrong_order))
        self.assertIn("forward AppState.stop to the storage pager", found)
        self.assertIn("invalidate the page and clear loading before cancelling", found)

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
