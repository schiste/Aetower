"""Screen the storage display path before compiling Swift."""

from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def body(source, name):
    match = re.search(rf"\bfunc {name}(?:<[^>]*>)?\(", source)
    return source[match.end():].partition("\n    }")[0] if match else ""


def issues(state, loader):
    state = state.partition("public final class AppState")[2] or state
    for name in (
        "loadStorageForDisplay", "loadStorageSituationForDisplay", "runStorageHygieneScan",
        "publishStorageSituation", "refreshLiveStorageVolumeCapacityIfNeeded",
    ):
        for operation in ("bridge.storageSituationJSON(", "StorageHygieneReportCacheStore.loadForDisplay(",
                          "StorageVolumeCapacityEnricher.enrich(", "decodeJsonQueryResult("):
            if operation in body(state, name):
                yield f"move {operation} off the main actor in {name}"
    if "loadStorageSituationForDisplay(" in body(state, "publishStorageHygieneCacheHit"):
        yield "a cache hit must not repeat the initial situation read"
    if "refreshRepositoryInventoryForVisibleCache(" in body(state, "ensureRepositoryInventoryResponsiveLoad"):
        yield "schedule inventory checks after display publication"
    for name in ("stop", "startStorageScanJob", "publishPreparedStorageHygieneResult"):
        if "storageDisplay.cancel(" not in body(state, name):
            yield f"retire pending display data in {name}"
    if "storageDisplay.load(" not in state or "storageDisplay.refreshCapacity(" not in state:
        yield "use the storage worker for display and volume reads"
    if "Task.isCancelled" not in loader or "weak owner" not in loader or "Task.detached" not in loader:
        yield "run cancellable display reads off the main actor with weak ownership"


class StorageDisplayTests(unittest.TestCase):
    def test_storage_display_access(self):
        loader = UI / "StorageDisplayLoader.swift"
        found = list(issues((UI / "AppState.swift").read_text(), loader.read_text() if loader.exists() else ""))
        self.assertFalse(found, "\n".join(found))

    def test_synthetic_blocking_access(self):
        bad = "func loadStorageForDisplay() { StorageHygieneReportCacheStore.loadForDisplay(roots: []) }"
        self.assertTrue(any("off the main actor" in issue for issue in issues(bad, "")))

    def test_synthetic_repeated_load(self):
        bad = "func publishStorageHygieneCacheHit() { loadStorageSituationForDisplay() }"
        self.assertIn("a cache hit must not repeat the initial situation read", issues(bad, ""))
