"""Guard the UI against blocking FFI reads inside inheriting Tasks."""
from pathlib import Path
import re
import unittest

UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
CALLS = re.compile(
    r"bridge\.(?:verifyTelemetryExport|entityProcessTreeJSON|explainAnomaliesJSON|memoryBreakdownJSON|"
    r"profileEntityJSON|wakeupAttributionJSON|selfMemoryAttributionJSON|persistence(?:Deep)?ScanJSON|"
    r"process(?:Inspect|OpenResources|Sample)JSON|resourceHoldersBy(?:Port|File)JSON|"
    r"historyRangeSummaryResult|loadHistoryPageResult|diffSnapshotsJSON)\("
)


def blocking(source):
    for match in CALLS.finditer(source):
        before = source[:match.start()]
        # A separate, synchronous write prerequisite returned to TrashService.
        if before.rfind("func cleanupActiveWriterProbe()") > before.rfind("\n    }"):
            continue
        if before.rfind("await worker.read({") <= max(before.rfind("\n    }"), before.rfind("}), !Task.isCancelled")):
            yield (before.count("\n") + 1, match.group())


def discarded_reads(source):
    for match in re.finditer(r"await\s+worker\.read\(\{(.*?)\}\)", source, re.S):
        if CALLS.search(match[1]) and re.search(r"\breturn\s*\}", match[1]):
            yield source.count("\n", 0, match.start()) + 1


class BridgeReadsTests(unittest.TestCase):
    def test_ui_bridge_calls_run_on_utility_executor(self):
        state = (UI / "AppState.swift").read_text()
        self.assertEqual(list(blocking(state)), [])
        self.assertIn("bridgeRequests.cancelAll()", state.split("func stop(", 1)[1].split("\n    }", 1)[0])
        self.assertIn("bridgeRequests.cancel(.telemetry)", state)
        worker = (UI / "BridgeReadQueue.swift").read_text()
        for guard in ("SerialExecutor", "queue.async", "Task.isCancelled", "jobs.removeValue"):
            self.assertIn(guard, worker)

    def test_inherited_task_is_not_a_background_queue(self):
        after = "await worker.read({ ok() }), !Task.isCancelled else { return }\nbridge.processInspectJSON("
        self.assertTrue(list(blocking(after)))
        self.assertTrue(list(blocking("Task(priority: .utility) { bridge.processSampleJSON(pid: pid) }")))

    def test_worker_must_return_the_bridge_value(self):
        state = (UI / "AppState.swift").read_text()
        self.assertEqual(list(discarded_reads(state)), [])
        diff = state.split("private func refreshHistorySnapshotDiff(", 1)[1].split("\n    }", 1)[0]
        self.assertRegex(diff, r"worker\.read\(\{\s*\(\) -> JsonQueryResult in\s+bridge\.diffSnapshotsJSON\(")
        self.assertIn("}), !Task.isCancelled else { return }", diff)
        self.assertIn("currentBefore == normalizedBefore, currentAfter == normalizedAfter", diff)

    def test_cancellation_after_read_is_outside_the_value_closure(self):
        call = "bridge.diffSnapshotsJSON()"
        guard = "guard !Task.isCancelled else { return }"
        self.assertEqual(list(discarded_reads(f"await worker.read({{ {call}\n{guard} }})")), [1])
        self.assertEqual(list(discarded_reads(f"await worker.read({{ {call} }})\n{guard}")), [])
