"""Process approval waits off the main actor and owns a PID until it settles."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def method(source, name):
    return source.partition(f"func {name}(")[2].partition("\n    }")[0]


def violations(controller, state):
    for call in re.finditer(r"bridge\.processAction(?:History)?JSON\(", controller):
        prefix = controller[:call.start()].split("\n    }")[-1]
        if "await worker.read" not in prefix:
            yield f"blocking bridge call on line {controller.count(chr(10), 0, call.start()) + 1}"
    for name in ("runProcessAction", "runVerifiedProcessAction"):
        submit = method(controller, name)
        if "reserveAction(" not in submit.split("await ", 1)[0]:
            yield f"{name} must reserve the PID before starting work"
        if not re.search(r"onSettled:.*?scheduleProcessActionSnapshotRefreshPulse\(", method(state, name), re.S):
            yield f"{name} starts the refresh window before settlement"
    reservation = method(controller, "reserveAction")
    if not re.search(r"actions\[pid\] == nil.*?actions\[pid\] = Task.*?await operation\(\).*?!Task.isCancelled",
                     reservation, re.S):
        yield "keep a single action owner until a live completion"
    if "processActionController.stop()" not in method(state, "stop"):
        yield "discard late process replies on stop"
    stop = method(controller, "stop")
    for owner in ("actions", "previews", "historyTask"):
        if owner not in stop:
            yield f"stop must retire {owner}"


class ProcessConsentTests(unittest.TestCase):
    def test_scoped_consent(self):
        found = list(violations((UI / "ProcessActionController.swift").read_text(),
                                (UI / "AppState.swift").read_text()))
        self.assertFalse(found, "\n".join(found))

    def test_synthetic_inherited_task(self):
        source = "func runVerifiedProcessAction() { Task(priority: .utility) { bridge.processActionJSON() } }"
        found = list(violations(source, "func runProcessAction() { scheduleProcessActionSnapshotRefreshPulse() }"))
        self.assertIn("blocking bridge call on line 1", found)
        self.assertIn("runVerifiedProcessAction must reserve the PID before starting work", found)
        self.assertIn("runProcessAction starts the refresh window before settlement", found)
