"""Settings must use the bundled CLI's link ownership checks."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def issues(installer, settings):
    card = settings.partition("private struct CommandLineToolCard: View")[2].partition(
        "private struct SettingsRowCard"
    )[0]
    source = installer + card
    if re.search(r"\b(?:removeItem|createSymbolicLink|createDirectory|unlink|symlink)\s*\(", source):
        yield "leave filesystem mutations to the CLI"
    if re.search(r"\bsudo\b|recoveryCommand|/bin/(?:ba|z)?sh\b|\bProcess\(", source):
        yield "do not execute or offer shell and administrator commands"
    if not all(token in installer for token in (
        "Contents/Helpers/aetower", "CommandCapture.run", "[action.rawValue]",
        "BridgeReadQueue(", "await worker.read", "task.fetch(owner: self",
    )):
        yield "capture the bundled helper on a cancellable background queue"
    if not re.search(r"guard !isBusy else \{ return \}\s+isBusy = true", installer):
        yield "reserve the action before scheduling work"
    if "task.cancel()" not in installer or "commandLineTool.stop()" not in settings:
        yield "cancel current work on Settings dismissal"
    if "CommandLineToolInstaller.currentState(" in settings:
        yield "avoid filesystem inspection while rendering Settings"
    if not all(token in card for token in ("perform(.install)", "perform(.uninstall)", ".disabled(installer.isBusy)")):
        yield "gate both Settings actions on the shared installer"


class SwiftCliInstallTests(unittest.TestCase):
    def test_settings_installation(self):
        found = list(issues((UI / "CommandLineToolInstaller.swift").read_text(),
                            (UI / "SettingsView.swift").read_text()))
        self.assertFalse(found, "\n".join(found))

    def test_rejects_foreign_link_removal_and_shell_advice(self):
        for unsafe in ("fileManager.removeItem(at: link)", "unlink(path)", "fs.createSymbolicLink(at: url)"):
            self.assertIn("leave filesystem mutations to the CLI", issues(unsafe, ""))
        for unsafe in ('"sudo rm"', 'Process()', 'executable = "/bin/sh"'):
            self.assertIn("do not execute or offer shell and administrator commands", issues(unsafe, ""))

    def test_rejects_lock_taken_after_scheduling(self):
        bad = "Task { guard !isBusy else { return }; await operation(); isBusy = true }"
        self.assertIn("reserve the action before scheduling work", issues(bad, ""))
