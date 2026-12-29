"""Scan replacements must wait for startup and serialize persistent publication."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def check_start(source):
    start = re.search(r"(?ms)^    func start\(.*?^    \}", source)
    if not start or not re.search(
        r"(?s)await previous\?\.value.*?guard !Task\.isCancelled.*?bridge\.storageScanStartJSON\(",
        start[0],
    ):
        raise AssertionError("A replacement scan must await prior startup and cancellation")
    if not re.search(
        r"(?s)guard await self\?\.acceptStart\(.*?else \{.*?job\.isActive, !job\.coalesced"
        r".*?bridge\.storageScanCancelJSON\(jobId: job\.jobId\)",
        start[0],
    ):
        raise AssertionError("Dispose only newly created active jobs returned after stop")
    if re.search(r"\bstartupTask\s*=\s*nil\b", source):
        raise AssertionError("Stopping must retain the startup barrier for the next scan")


def check_cache(source):
    writer = re.search(r"(?ms)^actor StorageScanCacheWriter \{.*?^\}", source)
    if not writer or not re.search(r"(?s)guard !Task\.isCancelled else \{ return \}.*?write\(\)", writer[0]):
        raise AssertionError("The serial cache writer must reject superseded scans")
    commit = re.search(r"(?ms)^([ \t]+)await writer\.commit \{(.*?)^\1\}", source)
    for store in ("StorageHygieneReportCacheStore", "StorageHygieneBaselineStore"):
        save = rf"\b{store}\s*\.\s*save\s*\("
        if not commit or not re.search(save, commit[2]) or len(re.findall(save, source)) != 1:
            raise AssertionError(f"Keep {store}.save inside the same serialized commit")


class StorageConcurrencyTests(unittest.TestCase):
    def test_startup_barrier(self):
        check_start((UI / "StorageScanController.swift").read_text())

    def test_serial_publication(self):
        check_cache((UI / "StorageHygieneDecodePipeline.swift").read_text())

    def test_synthetic_regressions(self):
        controller = (UI / "StorageScanController.swift").read_text()
        pipeline = (UI / "StorageHygieneDecodePipeline.swift").read_text()
        for sample in (
            controller.replace("await previous?.value", ""),
            controller.replace("!job.coalesced", "true"),
            controller + "\nstartupTask = nil",
        ):
            with self.assertRaises(AssertionError):
                check_start(sample)
        for sample in (
            pipeline.replace("guard !Task.isCancelled", "guard true"),
            pipeline + "\nStorageHygieneBaselineStore.save(baseline)",
        ):
            with self.assertRaises(AssertionError):
                check_cache(sample)
