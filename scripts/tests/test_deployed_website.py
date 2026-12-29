"""Exercise the HEAD runner with a local curl executable and no network access."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


RUNNER = Path(__file__).resolve().parents[1] / "check-deployed-website.py"
PAGES = [
    "/", "/assets/aetower-app-icon-preview.png", "/changelog/", "/docs/",
    "/docs/cli/", "/docs/mcp/", "/docs/mcp-tools/", "/docs/getting-started/",
    "/privacy/", "/security/", "/vs/activity-monitor/", "/ai-agent-monitoring/",
    "/sitemap.xml", "/llms.txt", "/robots.txt",
]
APPCAST = "/releases/appcast.xml"

# Hold all four members of the first batch until each has entered. On failure,
# the remaining three stay alive until the runner kills and reaps them.
CURL = r'''#!/bin/sh
set -eu
for url do :; done
path=${url#https://fixture.invalid}
printf '%s %s\n' "$$" "$path" >> calls
case " $* " in *" -I "*) ;; *) exit 90;; esac
case "$path" in
    /) slot=1;;
    /assets/*) slot=2;;
    /changelog/) slot=3;;
    /docs/) slot=4;;
    /releases/appcast.xml)
        case " $* " in *" -D - "*) ;; *) exit 91;; esac
        printf 'HTTP/1.1 200 Connection established\r\nX-Aetower-Release-Router: 1\r\n\r\n'
        if [ "$MODE" = bad_code ]; then code=404; else code=200; fi
        printf 'HTTP/2 %s\r\n' "$code"
        if [ "$MODE" != missing ]; then printf 'X-Aetower-Release-Router: 1\r\n'; fi
        printf '\r\n%s' "$code"
        exit 0;;
    *) printf '200'; exit 0;;
esac
: > "entered.$slot"
remaining=200
for id in 1 2 3 4; do
    while [ ! -f "entered.$id" ]; do
        [ "$remaining" -gt 0 ] || exit 92
        remaining=$((remaining - 1))
        sleep 0.01
    done
done
case "$MODE:$slot" in
    http:1) printf '503';;
    transport:1) exit 28;;
    http:*|transport:*) exec sleep 10;;
    *) printf '200';;
esac
'''


class DeployedWebsiteTests(unittest.TestCase):
    def run_checks(self, mode):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            curl = root / "curl"
            curl.write_text(CURL)
            curl.chmod(0o755)
            (root / "sleep").symlink_to(shutil.which("sleep"))
            result = subprocess.run(
                [sys.executable, "-B", str(RUNNER), "https://fixture.invalid", "test-project"],
                cwd=root, env={"PATH": work, "MODE": mode}, text=True, capture_output=True, timeout=5,
            )
            calls = [line.split() for line in (root / "calls").read_text().splitlines()]
            for pid, _ in calls:
                with self.assertRaises(ProcessLookupError):
                    os.kill(int(pid), 0)
            return result, [path for _, path in calls]

    def test_overlap_count_and_order(self):
        result, calls = self.run_checks("ok")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertCountEqual(calls, PAGES + [APPCAST])
        self.assertEqual(calls[-1], APPCAST)
        self.assertEqual(result.stdout.splitlines(), [
            *(f"  200 {path}" for path in PAGES),
            f"  200 {APPCAST} (router=1)",
            "website deployed to test-project",
        ])

    def test_missing_curl_keeps_command_not_found_status(self):
        with tempfile.TemporaryDirectory() as work:
            result = subprocess.run(
                [sys.executable, "-B", str(RUNNER), "https://fixture.invalid", "test-project"],
                cwd=work, env={"PATH": work}, text=True, capture_output=True, timeout=5,
            )
        self.assertEqual(result.returncode, 127)
        self.assertIn("curl:", result.stderr)

    def test_early_failure_reaps_batch_and_skips_tripwire(self):
        for mode, code in (("http", 1), ("transport", 28)):
            with self.subTest(mode=mode):
                result, calls = self.run_checks(mode)
                self.assertEqual(result.returncode, code)
                self.assertCountEqual(calls, PAGES[:4])
                self.assertEqual(result.stdout, "  503 /\n" if mode == "http" else "")
                if mode == "http":
                    self.assertIn("smoke check failed: /", result.stderr)

    def test_appcast_requires_final_response_marker_and_success_status(self):
        for mode in ("missing", "bad_code"):
            with self.subTest(mode=mode):
                result, calls = self.run_checks(mode)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(calls.count(APPCAST), 1)
                self.assertIn("APPCAST TRIPWIRE FAILED", result.stderr)
                self.assertIn("deployment-rollback on test-project", result.stderr)
                self.assertNotIn("website deployed", result.stdout)
