"""MCP startup should inspect client registrations exactly once, after any changes."""

import re
import unittest
from pathlib import Path


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def body(source, name):
    method = source.partition(f"func {name}(")[2].partition("\n    }")[0]
    return " ".join(re.sub(r"//[^\n]*", "", method).split())


def check_startup(start):
    if start.count("refreshClientStatuses()") != 1 or not re.search(
        r"ensureListener\(force: true, [^)]*\) "
        r"if autoRegisterClients, ensureAutomaticClientRegistration\(\) \{ return \} "
        r"refreshClientStatuses\(\)$",
        start,
    ):
        raise AssertionError("use the registration report or one final inspection, including on failure")


class McpStartupReadTests(unittest.TestCase):
    def test_startup(self):
        source = (UI / "LocalMcpController.swift").read_text()
        check_startup(body(source, "start"))
        automatic = body(source, "ensureAutomaticClientRegistration")
        self.assertIn("guard !automaticRegistrationAttempted else { return false }", automatic)
        self.assertIn("clientStatuses = report.statuses", automatic)
        self.assertNotIn("refreshClientStatuses()", automatic)

    def test_health_restart_is_independent(self):
        source = (UI / "LocalMcpController.swift").read_text()
        listener = body(source, "ensureListener")
        self.assertNotIn("refreshClientStatuses()", listener)
        self.assertRegex(body(source, "ensureServer"), r"if ensureListener\(.*?\) \{ refreshClientStatuses\(\) \}")

    def test_registration_returns_verified_statuses(self):
        register = body((UI / "LocalMcpClientRegistration.swift").read_text(), "registerSupportedClients")
        self.assertEqual(register.count("inspectStatuses("), 1)
        self.assertGreater(register.index("inspectStatuses("), register.rindex("upsert"))

    def test_rejects_repeated_inspection(self):
        with self.assertRaisesRegex(AssertionError, "one final inspection"):
            check_startup("ensureListener(force: true, mode: true) refreshClientStatuses() "
                          "if autoRegisterClients, ensureAutomaticClientRegistration() { return } "
                          "refreshClientStatuses()")
