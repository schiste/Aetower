"""Screen independent inventory reads and the serial Docker cleanup sequence."""

import re
import unittest
from pathlib import Path


SOURCE = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI/StorageRuntimeStorage.swift"


def check_probes(code):
    starts = re.findall(r"async let (\w+) = runner\.docker\(", code)
    if len(starts) != 5:
        raise AssertionError("overlap three required and two optional Docker reads")
    first, joined, remaining = code.partition(f"await ({', '.join(starts[:3])})")
    second, finished, last = remaining.partition(f"await ({', '.join(starts[3:])})")
    if not joined or first.count("async let ") != 3 or not finished or second.count("async let ") != 2:
        raise AssertionError("join each bounded group before starting the next")
    if "await inspectDanglingVolumes(names: danglingNames" not in last:
        raise AssertionError("inspect only after the volume list is available")


def check_cleanup(code):
    commands = ['"system", "df"', '"volume", "prune"', '"system", "prune"', '"fstrim"',
                "let postCleanupInventory ="]
    positions = [code.find(command) for command in commands]
    if -1 in positions or positions != sorted(positions) or "async let " in code:
        raise AssertionError("keep estimates, prunes, trim and post-clean verification ordered")


class RuntimeProbeIOTests(unittest.TestCase):
    def test_inventory(self):
        source = " ".join(SOURCE.read_text().split())
        check_probes(source.split("let capturedAt = Date()", 1)[1].split("return StorageRuntimeInventory(", 1)[0])

    def test_cleanup(self):
        check_cleanup(" ".join(SOURCE.read_text().split()).split("let started = Date()", 1)[1])

    def test_rejects_serial_inventory_and_overlapping_writes(self):
        with self.assertRaisesRegex(AssertionError, "overlap"):
            check_probes("let volumes = await runner.docker(volume) let images = await runner.docker(image)")
        with self.assertRaisesRegex(AssertionError, "ordered"):
            check_cleanup('"system", "df" async let a = "volume", "prune" '
                          '"system", "prune" "fstrim" let postCleanupInventory = await probe(using: runner)')
