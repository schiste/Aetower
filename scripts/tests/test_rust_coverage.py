"""The Rust coverage report must come from this run's test executables."""
from pathlib import Path
import runpy
import unittest

ROOT = Path(__file__).resolve().parents[2]


class RustCoverageTests(unittest.TestCase):
    def setUp(self):
        self.tool = runpy.run_path(str(ROOT / "scripts/measure-rust-coverage.py"))

    def test_artifacts_exclude_build_scripts_and_other_executables(self):
        artifact = self.tool["test_executable"]
        fixture = {"reason": "compiler-artifact", "executable": "/tmp/test", "profile": {"test": True}}
        self.assertEqual(artifact(fixture), Path("/tmp/test"))
        for change in ({"reason": "build-finished"}, {"executable": None}, {"profile": {"test": False}}):
            self.assertIsNone(artifact({**fixture, **change}))

    def test_only_workspace_source_lines_are_counted(self):
        summarize = self.tool["summarize"]
        def record(path):
            return {"filename": str(ROOT / path), "summary": {"lines": {"count": 10, "covered": 6}}}
        included = record("rust/crates/aetower-core/src/engine.rs")
        ignored = [record(name) for name in (
            "rust/crates/foo/src/tests/mod.rs", "rust/crates/foo/src/query_tests.rs",
            "rust/crates/foo/src/tests.rs", "rust/crates/foo/tests/external.rs", "rust/target/generated.rs", "vendor/lib.rs",
            "rust/crates/aetower-core/build.rs", "rust/crates/aetower-core/src/notes.md",
        )]
        measured = summarize([included, *ignored])
        self.assertEqual(measured, {"aetower-core": (6, 10)})
        for bad in ([], ignored, [{**included, "summary": {"lines": {"count": 0, "covered": 0}}}]):
            with self.assertRaises(ValueError):
                summarize(bad)

    def test_rejects_malformed_or_repeated_rows(self):
        path = ROOT / "rust/crates/aetower-core/src/engine.rs"
        for covered, count in ((1, 0), (12, 10), (6, 10), (-1, 1)):
            record = {"filename": str(path), "summary": {"lines": {"count": count, "covered": covered}}}
            with self.assertRaises(ValueError):
                self.tool["summarize"]([record, record] if covered == 6 else [record])
