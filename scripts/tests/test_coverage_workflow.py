"""Both instrumented test jobs must propagate failures and run without secrets."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class CoverageWorkflowTests(unittest.TestCase):
    def test_coverage_workflow(self):
        workflow = (ROOT / ".github/workflows/coverage.yml").read_text()
        for token in ("contents: read", "workflow_dispatch:", "ubuntu-24.04", "macos-15",
                      "rustup component add llvm-tools-preview", "python3 -B scripts/measure-rust-coverage.py",
                      "sh scripts/build-rust.sh", "sh scripts/measure-swift-coverage.sh"):
            self.assertIn(token, workflow)
        self.assertNotIn("continue-on-error", workflow)
        self.assertNotIn("secrets.", workflow)
        self.assertLess(workflow.index("sh scripts/build-rust.sh"),
                        workflow.index("sh scripts/measure-swift-coverage.sh"))
