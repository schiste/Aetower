"""Exercise the SwiftPM coverage driver and LLVM line accounting offline."""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


class SwiftCoverageTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve() / "fixture checkout"
        self.scripts = self.root / "scripts"
        self.scripts.mkdir(parents=True)
        for name in ("measure-swift-coverage.sh", "report-swift-coverage.py", "build-settings.sh"):
            self.assertTrue((ROOT / "scripts" / name).is_file(), name)
            shutil.copyfile(ROOT / "scripts" / name, self.scripts / name)
        self.report = self.root / "test coverage.json"
        self.summary = self.root / "job summary"
        self.summary.write_text("Earlier step\n")
        for tool in ("dirname", "python3"):
            (self.scripts / tool).symlink_to(shutil.which(tool))
        swift = self.scripts / "swift"
        swift.write_text("""#!/usr/bin/env python3
import json, os, sys
with open(os.environ["CALLS"], "a") as calls:
    print(json.dumps(sys.argv[1:]), file=calls)
if "--show-codecov-path" in sys.argv:
    print(os.environ["REPORT"])
else:
    sys.exit(int(os.environ["TEST_STATUS"]))
""")
        swift.chmod(0o755)

    def record(self, relative, covered, total):
        return {
            "filename": str(self.root / "macos" / relative),
            "summary": {"lines": {"covered": covered, "count": total}},
        }

    def measure(self, files, status=0):
        self.report.write_text(json.dumps({
            "type": "llvm.coverage.json.export", "data": [{"files": files}],
        }))
        return subprocess.run(
            ["/bin/sh", str(self.scripts / "measure-swift-coverage.sh")],
            cwd=self.root, text=True, capture_output=True, timeout=5,
            env={"PATH": str(self.scripts), "AETOWER_BUILD_JOBS": "2",
                 "CALLS": str(self.root / "calls"), "REPORT": str(self.report),
                 "GITHUB_STEP_SUMMARY": str(self.summary), "TEST_STATUS": str(status)},
        )

    def test_isolated_instrumentation_and_weighted_summary(self):
        run = self.measure([
            self.record("Sources/AetowerUI/Views/Panel.swift", 3, 5),
            self.record("Sources/AetowerBridge/Bridge.swift", 1, 3),
            self.record("Sources/AetowerApp/main.swift", 1, 2),
            self.record("Sources/AetowerBindings/generated.swift", 99, 99),
            self.record("Tests/AetowerUITests/Test.swift", 99, 99),
            self.record("Sources/AetowerUI/Notes.md", 99, 99),
            self.record("Other/Sources/AetowerUI/View.swift", 99, 99),
        ])
        self.assertEqual(run.returncode, 0, run.stderr)
        test, locate = map(json.loads, (self.root / "calls").read_text().splitlines())
        self.assertIn("--enable-code-coverage", test)
        self.assertIn("--show-codecov-path", locate)
        for args in (test, locate):
            self.assertEqual(args[0], "test")
            self.assertEqual(args[args.index("--package-path") + 1], str(self.root / "macos"))
            self.assertEqual(args[args.index("--scratch-path") + 1], str(self.root / "tmp/swift-coverage"))
        self.assertIn("| AetowerUI | 1 | 3 | 5 | 60.0% |", run.stdout)
        self.assertIn("| Total | 3 | 5 | 10 | 50.0% |", run.stdout)
        self.assertEqual(self.summary.read_text(), "Earlier step\n" + run.stdout)

    def test_zero_hits_are_valid_and_missing_targets_are_explicit(self):
        run = self.measure([self.record("Sources/AetowerUI/View.swift", 0, 7)])
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("| Total | 1 | 0 | 7 | 0.0% |", run.stdout)
        self.assertIn("| AetowerApp | 0 | — | — | — |", run.stdout)

    def test_missing_invalid_or_duplicate_lines_do_not_publish(self):
        name = "Sources/AetowerUI/View.swift"
        for files in ([], [self.record("Tests/Example.swift", 1, 1)],
                      [self.record(name, 0, 0)], [self.record(name, 2, 1)],
                      [self.record(name, 1, 1)] * 2):
            with self.subTest(files=files):
                run = self.measure(files)
                self.assertNotEqual(run.returncode, 0)
                self.assertIn("coverage", run.stderr)
                self.assertEqual(self.summary.read_text(), "Earlier step\n")

    def test_failed_tests_never_publish_stale_data(self):
        run = self.measure([self.record("Sources/AetowerUI/View.swift", 1, 1)], status=9)
        self.assertEqual(run.returncode, 9)
        self.assertEqual(self.summary.read_text(), "Earlier step\n")
