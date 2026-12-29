"""Long-running browser checks must retire with their owning settings draft."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def problems(settings, setup):
    if re.search(r"^\s*Task\s*\{", settings, re.M):
        yield "unowned settings task"
    if "try? await Task.sleep" in setup:
        yield "readiness loop ignores cancellation"
    for hook in (".onDisappear {", "func disableBrowserAttribution(", "func resetSettings("):
        if "cancelBrowserActivity()" not in settings.partition(hook)[2][:200]:
            yield f"{hook} must retire obsolete probes"
    if "revision: settings.chromiumEndpointRevision" not in settings or "endpoint: browserAttributionEndpoint" not in settings:
        yield "missing shared endpoint revision"
    observer = settings.partition(".onChange(of: browserProbeInput)")[2].partition(".onDisappear")[0]
    if "browserActivityInput != browserProbeInput" not in observer or "cancelBrowserActivity()" not in observer:
        yield "cancel only obsolete browser feedback"
    check = settings.partition("func checkBrowser(launch:")[2].partition("func disableBrowserAttribution")[0]
    if "browserActivityInput = input" not in check or "guard browserProbeInput == input" not in check:
        yield "keep matching startup probes and discard stale completions"
    if "browserActivityInput = browserProbeInput" not in check.partition("persistBrowserAttributionEndpoint(")[2]:
        yield "retain the just-persisted launch result"


class BrowserLifetimeTests(unittest.TestCase):
    def test_browser_lifetime(self):
        issues = problems((UI / "SettingsView.swift").read_text(), (UI / "BrowserAttributionSetup.swift").read_text())
        self.assertEqual(list(issues), [])

    def test_cancelled_poll(self):
        result = list(problems("Task { await probe() }", "try? await Task.sleep(for: poll)"))
        self.assertIn("unowned settings task", result)
        self.assertIn("readiness loop ignores cancellation", result)
