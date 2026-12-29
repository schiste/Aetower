"""Screen SwiftUI ownership and outbound Fleet polling without opening sockets."""

import re
import unittest
from pathlib import Path


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def compact(source):
    return " ".join(re.sub(r"//[^\n]*", "", source).split())


def check_view(code):
    if ".onDisappear { isVisible = false fleet.stop() }" not in code:
        raise AssertionError("stop the view-owned Fleet service on disappearance")
    if ".onAppear { isVisible = true" not in code or not re.search(
        r"\.onChange\(of: settings\.fleetEnabled\) \{ [^{}]+ in guard isVisible else", code
    ):
        raise AssertionError("hidden preference changes must not restart Fleet")


def check_callbacks(code):
    callbacks = re.findall(
        r"(?:connection\.stateUpdateHandler =|\.contentProcessed|connection\.receive\([^)]*\))"
        r" \{ ([^{}]*?) in\b", code
    )
    if len(callbacks) != 3 or any("weak connection" not in args for args in callbacks):
        raise AssertionError("capture the poll connection weakly in state, send and receive callbacks")


def check_finish(code):
    if code.count("activeConnections.remove") != 1 or not re.search(
        r"func finishPoll\([^)]*\) \{ guard activeConnections\[peerId\] === connection "
        r"else \{ return \} activeConnections.removeValue\(forKey: peerId\) "
        r"connection.stateUpdateHandler = nil connection.cancel\(\)", code
    ):
        raise AssertionError("release each current poll through one identity-checked finish")
    if not re.search(r"case \.failed, \.cancelled: self\.finishPoll\(", code):
        raise AssertionError("failed and cancelled polls must also clear their handlers")


class FleetLifetimeTests(unittest.TestCase):
    def test_view(self):
        check_view(compact((UI / "FleetView.swift").read_text()))

    def test_poll_callbacks(self):
        code = (UI / "FleetService.swift").read_text()
        check_callbacks(compact(code.split("private func pollPeers()", 1)[1]))

    def test_shared_finish(self):
        check_finish(compact((UI / "FleetService.swift").read_text()))

    def test_rejects_lifetime_regressions(self):
        with self.assertRaisesRegex(AssertionError, "hidden"):
            check_view(".onAppear { isVisible = true } .onDisappear { isVisible = false fleet.stop() } "
                       ".onChange(of: settings.fleetEnabled) { _, enabled in fleet.start(state: state) }")
        with self.assertRaisesRegex(AssertionError, "weakly"):
            check_callbacks("connection.stateUpdateHandler = { [weak self] value in connection.cancel() } "
                            ".contentProcessed { [weak connection] error in } "
                            "connection.receive() { [weak connection] data in }")
        with self.assertRaisesRegex(AssertionError, "identity"):
            check_finish("case .failed, .cancelled: activeConnections.removeValue(forKey: peerId)")
