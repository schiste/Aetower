"""Keep storage freshness and retry rules independent of the UI's effects."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def issues(state, policy):
    for decision in ("report", "situation", "drain"):
        if f"StorageEstimatePolicy.{decision}(" not in state:
            yield f"delegate {decision} decisions"
    if "enum StorageEstimatePolicy" not in policy:
        yield "missing storage estimate policy"
    if re.search(r"\b(?:AppState|StorageRootChangeJournal|Task|Date|ProcessInfo|UserDefaults)\b", policy):
        yield "pass facts and time into the policy without UI, journal or clock access"
    if re.search(r'reason: "(?:snapshot-warming-up|thermal-pressure)"|"Refresh Ready"', state):
        yield "move estimate and drain precedence out of AppState"
    active = state.partition("func storageEstimateActivity(")[2].partition("\n    }")[0]
    if not re.search(
        r"if activity\.progress != nil \{.*?_ = StorageRootChangeJournal\.summary\(\)\s+"
        r"_ = StorageRootChangeJournal\.lastChangeMillis\(\)", active, re.S,
    ):
        yield "preserve both active scan journal flushes in order"
    for argument in ("situation", "report"):
        owner = state.partition(f"func updateStorageEstimateStatus({argument}:")[2].partition("\n    }")[0]
        if "storageEstimateActivity()" not in owner:
            yield f"keep active scan effects on the {argument} path"


class StorageEstimateTests(unittest.TestCase):
    def test_pure_decisions_and_owned_effects(self):
        policy = UI / "StorageEstimatePolicy.swift"
        state = (UI / "AppState.swift").read_text()
        found = list(issues(state, policy.read_text() if policy.exists() else ""))
        self.assertFalse(found, "\n".join(found))

    def test_rejects_lost_flush_and_hidden_effects(self):
        missing = """func storageEstimateActivity() {
        if activity.progress != nil {
            _ = StorageRootChangeJournal.summary()
        }
    }"""
        found = list(issues(missing, "enum StorageEstimatePolicy { static let now = Date() }"))
        self.assertIn("preserve both active scan journal flushes in order", found)
        self.assertIn("pass facts and time into the policy without UI, journal or clock access", found)
