"""GitHub status reads overlap after metadata. SwiftUI views delegate HTTP."""
from pathlib import Path
import re
import unittest


SOURCES = Path(__file__).resolve().parents[2] / "macos/Sources"
CLIENT = SOURCES / "AetowerUI/RepositoryGitHubProviderClient.swift"
READS = {"fetchOpenPrCount", "fetchLatestPullRequests", "fetchLatestWorkflowRuns", "fetchLatestChecks"}
LAUNCH = re.compile(
    r"\basync\s+let\s+(\w+)\s*=\s*collectingWarnings\s*\{[^{}]*?"
    r"\bawait\s+(fetch\w+)\s*\([^{}]*\}"
)
VIEW = re.compile(
    r"(?:\bextension\s+|\bsome\s+|[:,]\s*)"
    r"(?:SwiftUI\.)?(?:View|ViewModifier|NSViewRepresentable|NSViewControllerRepresentable)\b"
)
RAW_REQUEST = re.compile(
    r"\b(?:URLSession|URLRequest|NSURLConnection|NWConnection)\b"
    r"|\.\s*(?:dataTask|uploadTask|downloadTask|webSocketTask)\s*\("
    r"|\.\s*(?:data|bytes|upload|download)\s*\(\s*(?:for|from|with)\s*:"
)


def check_status(source):
    status = source.split("func fetchStatus(", 1)[1].split("\n    }", 1)[0]
    metadata = re.search(r"try\s+await\s+get\(\s*GitHubRepositoryResponse\.self", status)
    tasks = list(LAUNCH.finditer(status))
    if len(tasks) != len(READS) or {task[2] for task in tasks} != READS:
        raise AssertionError("start all four independent GitHub status reads with async let")
    if not metadata or metadata.start() > tasks[0].start():
        raise AssertionError("resolve GitHub repository metadata before starting status reads")
    for task in tasks:
        join = re.search(rf"\bawait\s+{task[1]}\b", status)
        if not join or join.start() < tasks[-1].end():
            raise AssertionError(f"await {task[1]} only after all four status reads start")


def check_view(name, source):
    if "View" not in source:
        return
    source = re.sub(r"(?m)^[ \t]*//[^\n]*", "", source)
    if not VIEW.search(source):
        return
    request = RAW_REQUEST.search(source)
    if request:
        number = source.count("\n", 0, request.start()) + 1
        raise AssertionError(f"{name}:{number} delegate network requests to a client")


class ProviderIOTests(unittest.TestCase):
    def test_metadata_then_independent_reads(self):
        check_status(CLIENT.read_text())

    def test_views_delegate_requests_regardless_of_filename(self):
        for path in SOURCES.rglob("*.swift"):
            check_view(path.name, path.read_text())

    def test_rejects_serial_work_and_early_join(self):
        source = CLIENT.read_text()
        for regression in (
            source.replace("async let count =", "let count = await", 1),
            source.replace("async let pulls", "_ = await count\nasync let pulls", 1),
            source.replace("try await get(", "get(", 1),
        ):
            with self.assertRaises(AssertionError):
                check_status(regression)

    def test_network_boundary(self):
        for call in ("URLSession.shared.data(for: request)", "session.dataTask(with: url)",
                     "session.data(\nfor: request)",
                     "session.bytes(from: url)", "NWConnection(to: host, using: .tcp)"):
            with self.assertRaisesRegex(AssertionError, "delegate network requests"):
                check_view("Tile.swift", "struct Tile: View { " + call + " }")
            check_view("Client.swift", "struct Client { " + call + " }")
