from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
FLAG = re.compile(
    r"@State\s+(?:private\s+)?var\s+\w*(?:is|has)"
    r"(?:loading|loaded|submitting|failed|error|success|pending|running|completed|connecting|registering|disconnecting)\b"
    r"\s*(?::\s*Bool\b|=\s*(?:true|false)\b)", re.I
)
OAUTH_FIELD = re.compile(
    r"@State\s+(?:private\s+)?var\s+(?:isConnecting|isRegistering|isDisconnecting|statusMessage|userCode|verificationURI)\b"
)


def check_flags(source):
    for scope in re.split(r"(?m)^\s*(?:public |private )?(?:struct|class) ", source):
        if len(FLAG.findall(scope)) >= 3:
            raise AssertionError("Use a lifecycle enum")


def check_connector(source):
    if OAUTH_FIELD.search(source):
        raise AssertionError("Keep the active OAuth step, device prompt and outcome in one phase")
    if re.search(r"defer\s*\{[^}]*clearOAuthCredential", source):
        raise AssertionError("Clear credentials before waiting for remote revocation")


class UIStateTests(unittest.TestCase):
    def test_status_flags(self):
        for path in UI.rglob("*.swift"):
            source = path.read_text()
            with self.subTest(path=path):
                check_flags(source)

    def test_connector_lifecycles(self):
        for provider in ("GitHub", "Cloudflare"):
            with self.subTest(provider=provider):
                check_connector((UI / f"{provider}OAuthConnectorView.swift").read_text())

    def test_rejects_split_state_and_late_clear(self):
        with self.assertRaisesRegex(AssertionError, "lifecycle enum"):
            check_flags("@State var isLoading = false\n@State var isConnecting: Bool\n@State var hasError = false")
        for field in ("@State private var userCode: String?", "@State var isRegistering = false",
                      "defer { store.clearOAuthCredential(for: .cloudflare) }"):
            with self.assertRaises(AssertionError):
                check_connector(field)

    def test_history_has_one_owner(self):
        history = (UI / "HistoryView.swift").read_text()
        self.assertNotIn("historyDerivedIsLoading", history)
        self.assertIn("current == task", history)
