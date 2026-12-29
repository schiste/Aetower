from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/FleetService.swift"
FORBIDDEN = re.compile(r"""(?s)connection\.receive\([^\n]*?(?:(?!activeConnections\[peerId\]\s*===\s*connection|\n    \}).)*?\bapplyRemoteSnapshot\(|private func applyRemoteSnapshot\([^{]*\{(?:(?!\n    \}).)*?activeConnections\.removeValue""")


def check_framing(source):
    inbound = source.partition("private func handleIncoming(")[2].partition("// MARK: - Discover")[0]
    before_export, call, _ = inbound.partition("state.exportSnapshotJSON()")
    if not call or "guard incoming.count <" not in before_export or "case .complete" not in before_export:
        raise AssertionError("require a bounded, complete Fleet request before export")
    if "FleetHTTPFrame(.request)" not in before_export or "frame.append(" not in before_export:
        raise AssertionError("buffer fragmented Fleet requests")
    polling = source.partition("private func requestSnapshot(")[2].partition("private func finishPoll(")[0]
    if "FleetHTTPFrame(.response)" not in polling or "frame.append(" not in polling:
        raise AssertionError("require complete Fleet responses")


class FleetResponseOwnerTests(unittest.TestCase):
    def test_complete_messages(self):
        source = SOURCE.read_text()
        check_framing(source)
        with self.assertRaisesRegex(AssertionError, "before export"):
            check_framing(source.replace("case .complete", "case .partial"))
        with self.assertRaisesRegex(AssertionError, "responses"):
            check_framing(source.replace("FleetHTTPFrame(.response)", "nil"))

    def test_source(self):
        match = FORBIDDEN.search(SOURCE.read_text())
        if match:
            self.fail(f"{SOURCE.name}: fleet response owner: {match.group(0)}")

    def test_synthetic_violation(self):
        self.assertRegex("connection.receive(maximumLength: 1024) { self.applyRemoteSnapshot(body) }", FORBIDDEN)
