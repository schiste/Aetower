"""Enforce serial-await review on application sources in CI."""
from pathlib import Path
import runpy
import unittest


GATE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-await-loops.py"))


class AwaitLoopTests(unittest.TestCase):
    def test_application(self):
        self.assertEqual(list(GATE["scan"]()), [])

    def test_detects_new_reads_including_pollers(self):
        for name, body in (
            ("Route.swift", "for key in items {\n if allowed { try await\n load(key) }\n}"),
            ("worker.js", "for (const k of keys) { await fetch(k); }"),
            ("BrowserAttributionSetup.swift", "while retry { await probe(key); await probe(key) }"),
        ):
            with self.subTest(path=name):
                self.assertEqual(len(list(GATE["violations"](Path(name), body))), 1)

    def test_skips_paced_delays_comments_and_completed_loops(self):
        src = 'for k in items { await Task.sleep(for: delay) /* await read() */ }\nawait read()'
        src += '\nlet token = credentials(for: .github)\nTask { await publish(token) }'
        self.assertEqual(list(GATE["violations"](Path("UI.swift"), src)), [])
