"""Screen read-only PID publication and cooldown retention in AppState."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def method(source, name):
    return source.partition(f"func {name}(")[2].partition("\n    }")[0]


def check_publication(source):
    for name in ("runProcessInspection", "runProcessOpenResources", "runProcessSample"):
        if "runProcessReport(" not in method(source, name):
            raise AssertionError(f"{name} must validate launch identity before publication")
    body = method(source, "runProcessReport")
    if not re.search(
        r"await probe.read.*?await operation\(\).*?await probe.read.*?!Task.isCancelled"
        r".*?identity\.matches.*?publish\(",
        body,
        re.S,
    ):
        raise AssertionError("verify the same launch on return from the bridge")


def check_retirement(source):
    if "pruneProcessReports(" not in method(source, "publishSnapshotSlices"):
        raise AssertionError("retire changed launches on every fresh snapshot")
    body = method(source, "retireProcessReports")
    for name in ("processInspections", "processOpenResources", "processSamples",
                 "entityAnalysisLoadingKeys", "entityAnalysisErrorMessages",
                 "entityAnalysisUpdatedAtByKey", "bridgeRequests.cancel"):
        if name not in body:
            raise AssertionError(f"retire {name} on PID reuse")


def check_cooldowns(source):
    body = method(source, "applySnapshotRefreshResult")
    for field in ("lastAnomalyNotificationDates", "lastBudgetBreachDates", "lastTimelineNotificationDates"):
        if not re.search(rf"pruneExpiredCooldowns\(\s*&{field}\b", body):
            raise AssertionError(f"prune expired {field}")


class ProcessReportCacheTests(unittest.TestCase):
    def test_publication(self):
        check_publication((UI / "AppState.swift").read_text())

    def test_retirement(self):
        check_retirement((UI / "AppState.swift").read_text())

    def test_cooldowns(self):
        check_cooldowns((UI / "AppState.swift").read_text())

    def test_regressions(self):
        with self.assertRaisesRegex(AssertionError, "launch identity"):
            check_publication("func runProcessInspection(pid: UInt32) { processInspections[pid] = report }")
        with self.assertRaisesRegex(AssertionError, "changed launches"):
            check_retirement("func publishSnapshotSlices() { stalePrunePids = missingPids }")
        with self.assertRaisesRegex(AssertionError, "expired"):
            check_cooldowns("func applySnapshotRefreshResult() { lastBudgetBreachDates[key] = Date() }")
