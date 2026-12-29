"""Fast companion to Clippy, including the inactive side of platform cfgs."""

from pathlib import Path
import re
import unittest

CRATES = Path(__file__).resolve().parents[2] / "rust/crates"


def undocumented(source):
    preceding = []
    for line_no, text in enumerate(source.splitlines(), start=1):
        line = text.strip()
        if line.startswith("//"):
            preceding.append(line)
            continue
        # rustfmt can wrap just after an assignment operator.
        if line.startswith("let ") and line.endswith("="):
            continue
        if re.search(r"\bunsafe\s*(?:\{|impl\b)", line.split("//", 1)[0]):
            if not any(re.search(r"// SAFETY:\s+\S+", comment) for comment in preceding):
                yield line_no
        preceding.clear()


class UnsafeBoundaryTests(unittest.TestCase):
    def test_inactive_platforms_and_native_code(self):
        missing = [f"{path.relative_to(CRATES)}:{n}" for path in sorted(CRATES.rglob("*.rs"))
                   for n in undocumented(path.read_text(encoding="utf-8"))]
        self.assertFalse(missing, "Missing safety invariant\n" + "\n".join(missing))

    def test_no_process_wide_test_environment_writes(self):
        writes = re.compile(r"\benv::(?:set_var|remove_var)\s*\(")
        self.assertRegex("std::env::set_var(name, value)", writes)
        self.assertEqual([str(p.relative_to(CRATES)) for p in (CRATES / "aetower-mcp").rglob("*.rs")
                          if writes.search(p.read_text(encoding="utf-8"))], [])

    def test_full_and_package_gates(self):
        script = (CRATES.parents[1] / "scripts/ci-local.sh").read_text()
        invocations = [line for line in script.splitlines() if '"$CARGO_BIN" clippy ' in line]
        self.assertTrue(invocations)
        for command in invocations:
            self.assertIn("-D clippy::undocumented_unsafe_blocks", command)
        self.assertRegex(script, r'run "cargo test \(\$pkg\)"[^\n]* -- --test-threads=1')

    def test_fan_write_preflight(self):
        source = (CRATES / "aetower-sensors/src/platform.rs").read_text()
        for name in ("set_fan_min_rpm", "reset_fan_auto"):
            method = source.split(f"pub fn {name}(", 1)[1].split("\n}", 1)[0]
            before, _, after = method.partition("SmcConnection::open()")
            self.assertIn("validate_fan_id(fan_id)?", before)
            if name == "set_fan_min_rpm":
                self.assertIn("validate_fan_rpm(rpm)?", before)
                self.assertIn("prepare_write(min_key", after.split("apply_fan_settings(", 1)[0])
                self.assertIn("apply_fan_settings(mode, minimum,", after)
                self.assertIn("send_write(&automatic)", source.split("fn apply_fan_settings(", 1)[1])

    def test_poll_consumption_and_ownership(self):
        source = (CRATES / "aetower-mcp/src/reports/storage/events.rs").read_text()
        self.assertIn("impl Drop for ScheduledStream", source)
        self.assertIn("state.consumed", source)
        self.assertNotIn("for index in 0..event_count", source)

    def test_blank_unrelated_and_reused_comments_fail(self):
        fixture = """// SAFETY:
// Read the result.
let a = unsafe { read() };
// SAFETY: Success initialized the output buffer.
// Copy it before releasing the handle.
let b = unsafe { data.assume_init() };
unsafe { close() };
"""
        self.assertEqual(list(undocumented(fixture)), [3, 7])
