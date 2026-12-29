"""Keep export work proportional to the documents and process rows written."""

from pathlib import Path
import re
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/ExportController.swift"


def body(source, name):
    return source.split(f"func {name}(", 1)[1].split("\n    }", 1)[0]


def check_bundle(source):
    payload = body(source, "supportBundlePayload")
    if re.search(r"parseJson|JSONSerialization\.jsonObject|\.utf8\b", payload):
        raise AssertionError("reuse controlled values in the support bundle without reparsing")
    writer = body(source, "writeSupportBundlePackage")
    if writer.partition("removeItem(")[0].count("Self.prepareJSON(") != 2:
        raise AssertionError("prepare each document once before replacing the package")


def check_csv(source):
    presentation = body(source, "exportSnapshotCSV")
    if re.search(r"(?:snapshotCSV|processCSV)\(", presentation.partition("panel.runModal()")[0]):
        raise AssertionError("render CSV only after panel acceptance")
    loop = body(source, "processCSV").split("for component in", 1)[1]
    if "entity.friction" in loop or "entity.metrics" in loop:
        raise AssertionError("format each entity's metrics once")


class ExportWorkTests(unittest.TestCase):
    def test_support_bundle(self):
        check_bundle(SOURCE.read_text())

    def test_process_rows(self):
        check_csv(SOURCE.read_text())

    def test_synthetic_repeat_work(self):
        with self.assertRaisesRegex(AssertionError, "without reparsing"):
            check_bundle("func supportBundlePayload() { try parseJsonObject(text)\n    }")
        with self.assertRaisesRegex(AssertionError, "after panel acceptance"):
            check_csv("func exportSnapshotCSV() { snapshotCSV(snapshot: s); panel.runModal()\n    }")
        with self.assertRaisesRegex(AssertionError, "metrics once"):
            check_csv("func exportSnapshotCSV() { panel.runModal()\n    }\n"
                      "func processCSV() { for component in rows { format(entity.metrics) }\n    }")
