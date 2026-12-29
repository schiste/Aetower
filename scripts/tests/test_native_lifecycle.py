"""Check ownership at the macOS FFI boundaries even on non-Apple CI hosts."""

import re
import unittest
from pathlib import Path


CRATES = Path(__file__).resolve().parents[2] / "rust/crates"


def source(path):
    code = (CRATES / path).read_text()
    return " ".join(re.sub(r"//[^\n]*", "", code).split())


def check_service_release(code):
    if not re.search(r"IOServiceOpen\(service, [^;]+; IOObjectRelease\(service\);", code):
        raise AssertionError("release the matched SMC service before checking the open result")


class NativeLifecycleTests(unittest.TestCase):
    def test_host_send_rights(self):
        code = source("aetower-collector/src/lib.rs")
        self.assertEqual(len(re.findall(r"(?<!fn )mach_host_self\(\)", code)), 1,
                         "only HostPort may acquire host send rights")
        self.assertEqual(code.count("HostPort::acquire()"), 2, "guard both VM and CPU samples")
        self.assertTrue(re.search(r"impl Drop for HostPort [^}]*mach_port_deallocate\("
                                  r"mach_task_self_, self\.0\)", code), "release the host send right")

    def test_processor_info(self):
        code = source("aetower-collector/src/lib.rs")
        sample = code.split("fn per_core_ticks()", 1)[1].split("from_raw_parts", 1)[0]
        self.assertNotIn("core_count == 0", sample, "zero cores can still return a buffer")
        self.assertIn("let info = ProcessorInfo {", sample)
        self.assertTrue(re.search(r"impl Drop for ProcessorInfo [^}]*vm_deallocate\(", code),
                        "release the processor buffer")

    def test_smc_service(self):
        code = source("aetower-sensors/src/platform.rs")
        check_service_release(code)
        self.assertEqual(code.count("IOObjectRelease(service)"), 1)
        self.assertIn("IOServiceClose(self.conn)", code)

    def test_rejects_success_only_release(self):
        with self.assertRaisesRegex(AssertionError, "before checking"):
            check_service_release("let result = IOServiceOpen(service, task, 0, &mut conn); "
                                  "if result != 0 { return None; } IOObjectRelease(service);")

    def test_partial_path_array(self):
        code = source("aetower-mcp/src/reports/storage/events.rs")
        build = code.split("fn create_cf_paths_array(", 1)[1]
        self.assertIn("let mut paths = CFPathArray {", build.split("for root in roots")[0],
                      "own partial results before the first fallible path conversion")
        self.assertIn("paths.strings.push(string)", build.split("CFArrayCreate(")[0])
        self.assertIn("if !self.array.is_null() { CFRelease(self.array); } "
                      "for string in &self.strings { CFRelease(*string); }", code)
