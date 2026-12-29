"""Keep process sampling limits at the conversion from request to report."""

import re
import unittest
from pathlib import Path


SRC = Path(__file__).resolve().parents[2] / "rust/crates/aetower-mcp/src"
RECHECK = re.compile(r"\b(?:duration_seconds|top_stacks)\s*\)?\s*\.\s*(?:max|min|clamp)\(")


class ProcessSampleLimitTests(unittest.TestCase):
    def test_detects_repeated_limits(self):
        for expression in [
            "args.top_stacks.max(1)",
            "(*duration_seconds).clamp(1, MAX_PROFILE_DURATION_SECONDS)",
        ]:
            self.assertRegex(expression, RECHECK)
        self.assertNotRegex("ProcessSampleLimits::new(duration_seconds, top_stacks)", RECHECK)

    def test_normalize_once_for_mcp_and_ffi(self):
        sampling = "reports/process/sampling.rs"
        for path, start, end, constructs in [
            ("tools/process.rs", "fn tool_process_sample(", "\n    }", 0),
            ("reports/process.rs", "DynamicToolRequest::ProcessSample {", "DynamicToolRequest::ProcessActionHistory", 1),
            (sampling, "fn build_process_sample(", "\n}", 0),
            (sampling, "fn process_sample_json(", "\n}", 1),
        ]:
            with self.subTest(path=path, scope=start):
                source = (SRC / path).read_text()
                offset = source.index(start)
                stop = source.index(end, offset)
                lines = [1 + source.count("\n", 0, m.start())
                         for m in RECHECK.finditer(source, offset, stop)]
                self.assertFalse(lines, f"{path}:{lines} repeats process sample limits")
                self.assertEqual(source.count("ProcessSampleLimits::new(", offset, stop), constructs)
