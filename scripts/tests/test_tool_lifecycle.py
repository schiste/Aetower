"""Prevent eslogger probes and loopback collectors from outliving their callers."""

import re
import unittest
from pathlib import Path


CRATES = Path(__file__).resolve().parents[2] / "rust/crates"


def compact(source):
    return re.sub(r"\s+", "", re.sub(r"//[^\n]*", "", source))


def check_probe(code):
    poll = compact(code).partition("child.try_wait()")[2].partition(".context(")[0]
    if not re.match(r"\.inspect_err\(\|_\|\{[^}]*child\.kill\(\);[^}]*child\.wait\(\);", poll):
        raise AssertionError("kill and reap eslogger before propagating a polling error")


def check_join(code):
    spawned = compact(code).partition("letcollector=")[2]
    pending, joined, _ = spawned.partition("collector.join()")
    if not joined or "?" in pending or "cancelled.store(true," not in pending:
        raise AssertionError("cancel on export failure and join before returning")


class ToolLifecycleTests(unittest.TestCase):
    def test_eslogger_probe(self):
        code = (CRATES / "aetower-helper/src/main.rs").read_text()
        check_probe(code.split("fn probe_endpoint_security_status(", 1)[1])

    def test_collector_join(self):
        check_join((CRATES / "aetower-bench/src/main.rs").read_text())

    def test_bounded_accept(self):
        code = compact((CRATES / "aetower-bench/src/main.rs").read_text())
        self.assertTrue("listener.set_nonblocking(true)" in code.split("listener.accept()")[0],
                        "accept must not block indefinitely")
        self.assertTrue("poll_loopback(cancelled,deadline,||listener.accept())" in code,
                        "bound the listener wait and observe cancellation")
        self.assertTrue("Instant::now()>=deadline" in code and "cancelled.load(" in code)

    def test_rejects_early_returns(self):
        with self.assertRaisesRegex(AssertionError, "reap eslogger"):
            check_probe('child.try_wait().context("poll")?;')
        with self.assertRaisesRegex(AssertionError, "join before returning"):
            check_join("let collector = scope.spawn(collect); verify_export()?; "
                       "cancelled.store(true, Ordering::Relaxed); collector.join();")
