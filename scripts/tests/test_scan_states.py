from pathlib import Path
import re
import unittest


CRATES = Path(__file__).resolve().parents[2] / "rust/crates"
FLAGS = re.compile(r"\b(?:is|has)_(?:pending|queued|running|started|processing|processed|done|complete[d]?|failed|cancel[l]?ed|paused|finished)\s*:\s*(?:AtomicBool|bool)\b")


class ScanStateTests(unittest.TestCase):
    def test_lifecycle_flags(self):
        for path in CRATES.glob("*/src/**/*.rs"):
            for name, fields in re.findall(r"\bstruct\s+(\w+)[^;{}]*\{([^{}]*)\}", path.read_text()):
                self.assertLess(len(FLAGS.findall(fields)), 3, f"{path}:{name} needs a lifecycle enum")

    def test_worker_updates_are_centralized(self):
        jobs = CRATES / "aetower-mcp/src/reports/storage/jobs.rs"
        self.assertEqual(re.findall(r"state\.status\s*=(?!=)\s*([^;]+);", jobs.read_text()), ["next"])
