"""Check AppState request ownership, teardown and local reset results."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
BYPASS = re.compile(r"\bhistory(?:IsLoading(?:More)?|LoadStatus|LoadError)\s*=(?!=)")
IGNORED = re.compile(
    r"(?m)^[ \t]*(?:_\s*=\s*)?[\w.()]+[.](?:storeBinaryReputationKey|storeManualToken|"
    r"resetToDefaults|clearHistory|clearDiagnostics|resetAll)\s*\("
)


class HistoryStateTests(unittest.TestCase):
    def test_no_independent_lifecycle_writes(self):
        source = (UI / "AppState.swift").read_text()
        issues = [source.count("\n", 0, m.start()) + 1 for m in BYPASS.finditer(source)]
        self.assertFalse(issues, f"AppState.swift:{issues} use the history load phase")
        for method in ("loadHistory", "loadMoreHistory"):
            body = source.split(f"func {method}(", 1)[1].split("\n    }", 1)[0]
            callback = body.split("await MainActor.run {", 1)[1]
            self.assertRegex(callback, r"^\s*guard let self,\s*!Task\.isCancelled,\s*self\.historyLoadPhase\.owns\(")
        self.assertTrue("func clearHistoryChecked()" in source, "report history reset failures")
        clear = source.split("func clearHistoryChecked()", 1)[1].split("\n    }", 1)[0]
        self.assertLess(clear.index("bridge.clearHistory()"), clear.index("cancelHistoryRequests()"))
        self.assertLess(clear.index("cancelHistoryRequests()"), clear.index("historySnapshots = []"))

    def test_detects_status_side_channels(self):
        for example in ("historyIsLoading = false", "self.historyIsLoadingMore=true", "historyLoadError = nil"):
            self.assertRegex(example, BYPASS)
        self.assertNotRegex("historyIsLoading == true", BYPASS)

    def test_stop_releases_scan_state(self):
        stop = (UI / "AppState.swift").read_text().split("storageScanController.stop()", 1)[1].split("\n    }", 1)[0]
        self.assertIn("storageHygieneIsLoading = false", stop)
        self.assertIn("storageScanJob = nil", stop)


class SettingsResetTests(unittest.TestCase):
    def test_apply_and_reset_handle_failures(self):
        source = (UI / "SettingsView.swift").read_text()
        lines = [
            1 + source.count("\n", 0, m.start()) for m in IGNORED.finditer(source)
            if not source[:m.start()].rstrip().endswith(",")  # multiline guard
        ]
        self.assertFalse(lines, f"SettingsView.swift:{lines} check mutation results")
        self.assertRegex(source, r"if applyIntegrationAndTelemetrySettings\([^)]*\)\s*\{\s*state.verifyTelemetryExport")
        for operation in ("resetToDefaultsChecked", "clearHistoryChecked", "clearDiagnosticsChecked"):
            self.assertIn(operation + "(", source)
        apply = source.split("func applyIntegrationAndTelemetrySettings(", 1)[1].split("\n    }", 1)[0]
        self.assertRegex(apply, r"(?s)try credentialDraft\.save\(.*\.apply\(to: settings\)")

    def test_draft_writes_use_current_revision(self):
        for name in ("SettingsView.swift", "ProjectsView.swift"):
            source = (UI / name).read_text()
            with self.subTest(path=name):
                self.assertIsNone(re.search(r'\.store(?:ManualToken|BinaryReputationKey)\((?!"")', source))
                self.assertIn("credentialDraft.save(", source)
        store = (UI / "SettingsStore.swift").read_text()
        self.assertTrue("CredentialDraft.invalidateAll()" in store, "reset must invalidate live connector leases")
        self.assertTrue("authority.revision" in store, "reject a stale credential draft")

    def test_reset_fixture_uses_injected_secrets(self):
        fixture = (UI.parents[1] / "Tests/AetowerUITests/SettingsStoreTests.swift").read_text()
        self.assertFalse(".resetToDefaults()" in fixture, "inject test credentials before resetting")
        self.assertIn(".resetToDefaultsChecked(secrets:", fixture)

    def test_rejects_unchecked_actions(self):
        for sample in ("settings.resetToDefaults()", "state.clearHistory()", "store.storeManualToken(token)"):
            self.assertRegex(sample, IGNORED)
