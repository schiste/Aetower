"""Screen native process and filesystem inputs before compiling Rust."""

import re
import unittest
from pathlib import Path


CRATES = Path(__file__).resolve().parents[2] / "rust/crates"
REPORTS = CRATES / "aetower-mcp/src/reports"
UNCHECKED = re.compile(
    r"\bpid\s+as\s+(?:libc::(?:c_int|pid_t)|i32|_)\b"
    r"|\b(?:argmax_)?mib\.len\(\)\s+as\s+"
    r"|\bstat\.f_bsize\s+as\s+"
)


class NativeBoundaryTests(unittest.TestCase):
    def test_synthetic_narrowing(self):
        for expression in ("pid as libc::c_int", "mib.len() as _", "stat.f_bsize as u64"):
            self.assertRegex(expression, UNCHECKED)
        self.assertNotRegex("libc::c_int::try_from(pid)", UNCHECKED)

    def test_darwin_procargs(self):
        code = (REPORTS / "process/inspection.rs").read_text()
        lines = [1 + code.count("\n", 0, m.start()) for m in UNCHECKED.finditer(code)]
        self.assertFalse(lines, f"process/inspection.rs:{lines}: unchecked native conversion")
        # KERN_PROCARGS2 is a Darwin ABI, including its sysctl name length.
        start = code.index("fn procargs_environment(")
        self.assertTrue(code[:start].rstrip().endswith('#[cfg(target_os = "macos")]'))
        self.assertIn("libc::sysctl(", code[start:code.index("\n}", start)])

    def test_filesystem_block_size(self):
        code = (REPORTS / "storage/report.rs").read_text()
        lines = [1 + code.count("\n", 0, m.start()) for m in UNCHECKED.finditer(code)]
        self.assertFalse(lines, f"storage/report.rs:{lines}: unchecked native conversion")
        self.assertTrue("u64::try_from(stat.f_bsize)" in code, "check signed statfs block size")

    def test_user_supplied_pids(self):
        for path, function in [
            (REPORTS / "process.rs", "validate_pid"),
            (CRATES / "aetower-helper/src/main.rs", "parse_process_action_pids"),
        ]:
            with self.subTest(path=path):
                code = path.read_text()
                start = code.index(f"fn {function}(")
                body = code[start:code.index("\n}", start)]
                self.assertRegex(body, r"(?:libc::pid_t|i32)::try_from\(pid\)")
