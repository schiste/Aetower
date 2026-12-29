"""Release downloads need an abort signal and owners for both stream branches."""
from pathlib import Path
import re
import unittest


WORKER = Path(__file__).resolve().parents[2] / "infra/release-router/src/worker.js"


def check_lifetime(source):
    problems = []
    if not re.search(r"\bsignal\s*:\s*request\.signal\b", source):
        problems.append("missing client abort signal")
    if "ctx.waitUntil(" not in source:
        problems.append("missing background cache lifetime")
    if re.search(r"\bcache\.put\([^;]*\.clone\(\)", source):
        problems.append("unowned cache clone")
    if source.count("discard(") < 3 or ".cancel()" not in source:
        problems.append("missing cleanup for unused cache or origin body")
    if re.search(r"\bawait\s+(?:discard\(|[^;]*?\.cancel\(\))", source):
        problems.append("blocking cancellation of a single tee branch")
    if problems:
        raise AssertionError("release Worker: " + ", ".join(problems))


class ReleaseLifetimeTests(unittest.TestCase):
    def test_worker(self):
        check_lifetime(WORKER.read_text())

    def test_rejects_lost_and_blocking_branches(self):
        for expression, message in (
            ("await cache.put(key, response.clone());", "unowned cache clone"),
            ("await response.body.cancel();", "blocking cancellation"),
        ):
            with self.subTest(expression=expression), self.assertRaisesRegex(AssertionError, message):
                check_lifetime(expression)
