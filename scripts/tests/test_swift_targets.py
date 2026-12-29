from graphlib import CycleError
from pathlib import Path
import runpy
import unittest


ROOT = Path(__file__).resolve().parents[2]
CHECK = runpy.run_path(ROOT / "scripts/check-swift-targets.py")


class SwiftTargetTests(unittest.TestCase):
    def test_declared_application_layers(self):
        CHECK["check"](ROOT / "macos")

    def test_reject_bypassing_bridge_and_cycles(self):
        source = (ROOT / "macos/Package.swift").read_text()
        for caller, dependency, error in [
            ("AetowerUI", "AetowerBindings", ValueError),
            ("AetowerBridge", "AetowerApp", CycleError),
        ]:
            with self.subTest(caller=caller):
                edges = CHECK["graph"](source)
                edges[caller].add(dependency)
                with self.assertRaises(error):
                    CHECK["validate"](edges)

    def test_literal_alias_and_import_forms(self):
        self.assertEqual(CHECK["graph"]('.target(name: "App", dependencies: ["Kit"])'), {"App": {"Kit"}})
        for text in ("@_exported import UI", "import struct UI.Widget", "public import UI"):
            self.assertEqual(CHECK["IMPORT"].findall(text), ["UI"])
        with self.assertRaises(ValueError):
            CHECK["graph"]('.target(name: "App", dependencies: sharedModules)')
