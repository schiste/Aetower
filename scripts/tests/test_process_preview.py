"""Both preview paths must require the same target identities before execution."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def guarded(source, execute):
    check = source.partition("ProcessActionPreviewPolicy.validate(")[2]
    targets = check.partition(".ready(")[2]
    return execute in targets and "expectedTargets:" in targets


class PreviewPolicyTests(unittest.TestCase):
    def test_quick_stop_and_operator_share_policy(self):
        controller = (UI / "ProcessActionController.swift").read_text()
        quick = controller.split("func runVerifiedProcessAction(", 1)[1].split("\n    }", 1)[0]
        self.assertTrue(guarded(quick, "executeProcessAction("))
        self.assertEqual(len(re.findall(r"dryRun:\s*false\b", controller)), 1)
        panel = (UI / "ProcessOperatorPanel.swift").read_text()
        preview = panel.split("func actionPreview(", 1)[1].split("\n    }", 1)[0]
        self.assertTrue(guarded(preview, "state.runProcessAction("))
        self.assertTrue("ProcessActionPreviewPolicy.haveStableIdentity(" in panel)

    def test_rejects_nonempty_only_and_late_guards(self):
        submit = "executeProcessAction(expectedTargets: preview.targetIdentities)"
        self.assertFalse(guarded("guard !ids.isEmpty else { return }; " + submit, "executeProcessAction("))
        self.assertFalse(guarded(submit + "; ProcessActionPreviewPolicy.validate(", "executeProcessAction("))
