"""Restrict environment reads and private Swift diagnostic data."""
from pathlib import Path
import re
import unittest


SOURCES = Path(__file__).resolve().parents[2] / "macos/Sources"
CONFIG = SOURCES / "AetowerUI/RuntimeConfiguration.swift"
ENV = re.compile(r"\bProcessInfo\s*\.\s*processInfo\s*\.\s*environment\b|\bgetenv\s*\(")
PUBLIC_DETAIL = re.compile(r"\b(?:event\.message|fieldSummary)\s*,\s*privacy\s*:\s*\.public\b")
RAW_AUTOMATION_MESSAGE = re.compile(r"\\\(\s*(?:rule\.name|event\.title|rule\.actionValue|value\b)")
RAW_ACTION = re.compile(
    r'DiagnosticsField\s*\(\s*key:\s*(?:"action_value"\s*,\s*value:(?!\s*"<redacted>"\s*\))'
    r'|"(?:rule|event)"\s*,\s*value:\s*(?:rule\.name|event\.title)\b)'
)


class SwiftConfigTests(unittest.TestCase):
    def test_environment_boundary(self):
        for target in ("AetowerApp", "AetowerUI", "AetowerBridge"):
            for path in (SOURCES / target).rglob("*.swift"):
                if path != CONFIG:
                    with self.subTest(path=path):
                        self.assertIsNone(ENV.search(path.read_text()), "Read process configuration at startup")

    def test_private_diagnostics(self):
        state = (SOURCES / "AetowerUI/AppState.swift").read_text()
        for rule in (PUBLIC_DETAIL, RAW_ACTION):
            with self.subTest(rule=rule):
                self.assertIsNone(rule.search(state), "Keep automation and diagnostic details private")

    def test_automation_message_omits_user_content(self):
        state = (SOURCES / "AetowerUI/AppState.swift").read_text()
        action = state.split("private func executeAutomationAction(", 1)[1].split("\n    }", 1)[0]
        self.assertIsNone(RAW_AUTOMATION_MESSAGE.search(action))
        self.assertRegex(r'Automation \(rule.name) triggered', RAW_AUTOMATION_MESSAGE)

    def test_rejects_env_and_public_log_details(self):
        for sample in ("ProcessInfo.processInfo.environment", 'getenv("ENV")'):
            self.assertRegex(sample, ENV)
        for sample in ("event.message", "fieldSummary"):
            self.assertRegex(f"{sample}, privacy: .public", PUBLIC_DETAIL)
            self.assertNotRegex(f"{sample}, privacy: .private", PUBLIC_DETAIL)
        self.assertRegex('DiagnosticsField(key: "action_value", value: value)', RAW_ACTION)
        self.assertRegex('DiagnosticsField(key: "rule", value: rule.name)', RAW_ACTION)
        self.assertNotRegex('DiagnosticsField(key: "action_value", value: "<redacted>")', RAW_ACTION)
