"""Reject raw JSON recovery paths and competing export privacy defaults."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"
FULL_ONLY = re.compile(r"guard\s+privacyTier\s*!=\s*\.full\s+else\s*\{\s*return\s+json\s*\}")
RAW_RECOVERY = re.compile(r"(?:\breturn\s+|\?\?\s*)json\b|\btry[?!]\s+(?:Self\.)?exportControlledJson\(")


def check_export(source):
    if RAW_RECOVERY.search(FULL_ONLY.sub("", source)):
        raise AssertionError("Raw JSON must only be returned for explicit full exports")


def check_string_classification(source):
    classifier = source.split("func shouldRedactStringValue(", 1)[1].split("\n    }", 1)[0]
    if "isSensitiveExportKey(" in classifier or re.search(r"\bkey\s*:", classifier):
        raise AssertionError("Classify the key once before examining the string content")


class ExportPrivacyTests(unittest.TestCase):
    def test_controller(self):
        check_export((UI / "ExportController.swift").read_text())

    def test_string_classification_uses_content_only(self):
        check_string_classification((UI / "ExportController.swift").read_text())

    def test_rejects_repeated_key_classification(self):
        with self.assertRaisesRegex(AssertionError, "Classify the key once"):
            check_string_classification("func shouldRedactStringValue(_ value: String) { isSensitiveExportKey(key) }")

    def test_support_metadata_uses_selected_privacy_tier(self):
        controller = (UI / "ExportController.swift").read_text()
        for summary in ("settingsSummary", "diagnosticsOverviewSummary", "sessionHealthSummary", "historySummary"):
            with self.subTest(summary=summary):
                self.assertTrue(f"protected({summary}(" in controller, f"Unfiltered support {summary}")

    def test_settings_share_tier_resolution(self):
        settings = (UI / "SettingsStore.swift").read_text()
        self.assertTrue(
            "self.exportPrivacyTier = Self.persistedExportPrivacyTier(defaults: defaults)" in settings,
            "SettingsStore must use the persisted export privacy resolver",
        )

    def test_synthetic_fallback(self):
        check_export("guard privacyTier != .full else { return json }")
        for text in ("catch { return json }", "return encoded ?? json", "try? Self.exportControlledJson(json)"):
            with self.subTest(text=text), self.assertRaisesRegex(AssertionError, "Raw JSON"):
                check_export(text)
