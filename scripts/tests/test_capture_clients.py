"""Storage and MCP registration must use the same timed command owner."""
from pathlib import Path
import runpy
import unittest


CAPTURE = runpy.run_path(str(Path(__file__).with_name("test_swift_capture.py")))
check_client = CAPTURE["check_client"]


class CaptureClientTests(unittest.TestCase):
    def test_command_clients(self):
        for name in ("StorageRuntimeStorage.swift", "LocalMcpClientRegistration.swift"):
            with self.subTest(file=name):
                source = (CAPTURE["UI"] / name).read_text()
                check_client(name, source)
                self.assertNotIn("process.isRunning", source)

    def test_rejects_wait_before_read(self):
        with self.assertRaisesRegex(AssertionError, "route captured output"):
            check_client("unsafe.swift", "process.waitUntilExit()\nhandle.readDataToEndOfFile()")
